# frozen_string_literal: true

# AMI/image-currency driven recycle helper.
#
# ---------------------------------------------------------------- deploy ----
#
# Use `kubectl cp`, NOT `exec -i` with a shell redirect: that can close stdin
# before the remote `cat` drains it, and an empty file `load`s clean while
# defining nothing. Always compare the checksums.
#
#   cd ~/Development/ubicloud
#   F=ch-internal/deploy/api/scripts/ami_recycle.rb   # on a branch:
#   # git show origin/<branch>:$F > /tmp/ar.rb && F=/tmp/ar.rb
#
#   C=production-us-west-2-clickgres             # see the table below
#   N=clickgres-workers
#   POD=$(kubectl --context $C -n $N get pod \
#     -l app.kubernetes.io/component=clickgres-workers-sleeper -o name | head -1 | cut -d/ -f2)
#   kubectl --context $C cp $F $N/$POD:/tmp/ami_recycle.rb
#   kubectl --context $C -n $N exec $POD -- md5sum /tmp/ami_recycle.rb   # these two
#   md5 -q $F                                                           # must match
#
# The sleeper pod is picked by label, so `cg goto-pry <env>` lands on the same
# one. It rolls often - re-copy when it does, and re-`load` in any pry session
# that was already open, since Ruby keeps the module from the first load.
#
#   env    cloud   kubectl context
#   dev    aws     development-us-west-2-clickgres
#   dev    gcp     gke_ch-pg-dev_us-east1_development-us-east1-clickgres
#   stg    aws     staging-eu-west-1-clickgres
#   stg    gcp     gke_ch-pg-staging_us-central1_staging-us-central1-clickgres
#   prod   aws     production-us-west-2-clickgres
#   prod   gcp     gke_ch-pg-production_us-east1_production-us-east1-clickgres
#
# Then `cg goto-pry dev|stg|prod` (add `--cloud gcp` for the GCP rows) and:
#
#   load "/tmp/ami_recycle.rb"
#
# ------------------------------------------------------------------ usage ----
#
#   AmiRecycle.report                                  # fleet overview, changes nothing
#   AmiRecycle.report("pgxxx") / report(%w[pgaaa pgbbb])
#   AmiRecycle.resource_all("pgxxx")                   # 1: whole resource
#   AmiRecycle.bulk_resource_all(limit: 10)            #    same, across resources
#   AmiRecycle.next_standby("pgxxx")                   # 2: one standby at a time
#   AmiRecycle.primary("pgxxx")                        # 3: primary, after standbys
#   AmiRecycle.bulk_standbys(limit: 10)                # 4: standbys
#   AmiRecycle.bulk_read_replicas(limit: 10)           # 5: read replicas
#   AmiRecycle.bulk_primaries(limit: 10)               # 6: primaries, LAST
#   AmiRecycle.take_backup("pgxxx")                    # fresh base backup
#   AmiRecycle.backup_status("pgxxx")
#   AmiRecycle.bulk_take_backup(limit: 10)             # bulk fresh backups
#   AmiRecycle.status(WAVE)                            # compact progress, true when done
#   AmiRecycle.report(WAVE, compact: true)             # same, via report
#   AmiRecycle.report(WAVE, compact: true, only: :not_upgraded)   # hide finished ones
#     only: :all | :not_upgraded | :pending | :in_progress | :upgraded
#   AmiRecycle.drain(ubids: WAVE, action: :bulk_standbys, dry_run: false)
#   AmiRecycle.drain(ubids: WAVE, dry_run: false, action:                # serial phases
#     %i[bulk_take_backup bulk_standbys bulk_read_replicas bulk_primaries])
#
# Bulk actions accept ubids: ["pgaaa", "pgbbb"] to work a specific list in the
# order given, instead of sweeping the whole fleet.
#
# Every action defaults to dry_run: true. Pass dry_run: false to actually set
# semaphores.
module AmiRecycle
  # `recycle` is the platform-maintenance flavour: it sets
  # PostgresResource#pending_platform_maintenance?, so the customer maintenance
  # window applies. `recycle_by_user_request` would skip the window for projects
  # with the postgres_maintenance_window_platform_only feature flag.
  SEMAPHORE = :recycle

  # Semaphores that mean "this resource is already mid-operation, keep out".
  BUSY = /\Arecycle|\Adestroy|take_over|\Afence\z|\Aconverge\z/

  # Don't re-backup a timeline that already has one this recent. A basebackup is
  # the most expensive thing here, and one taken 2h ago leaves little WAL to
  # replay anyway. Pass min_age_h: 0 to force.
  MIN_BACKUP_AGE_HOURS = 2

  # A model's strand shares its id (one_to_one :strand, key: :id), so a strand
  # id never needs a separate lookup.
  #
  # Everything a sweep needs is eager-loaded in one pass: the per-server
  # PgAwsAmi lookup and the per-server Semaphore query were the two costs that
  # scaled with fleet size.
  EAGER = [:strand, :semaphores, :location, :timeline,
    {read_replicas: [{servers: [:vm]}]},
    {servers: [:vm, :strand, :semaphores, :timeline]}].freeze

  # Cleared at the entry of every command, so a long pry session never reads
  # stale state while one command stops repeating identical lookups.
  def self.reset_cache!
    @image_cache = {}
    @converge_cache = nil
    nil
  end

  def self.image_cache
    @image_cache ||= {}
  end

  # One query for "which resources have a converge child", instead of one per
  # resource inside blocked().
  def self.prefetch_converge(pgs)
    @converge_cache = Strand
      .where(parent_id: pgs.map(&:id), prog: "Postgres::ConvergePostgresResource")
      .select_map(:parent_id).to_set
  end

  def self.converge_running?(pg)
    return @converge_cache.include?(pg.id) if @converge_cache

    !pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").empty?
  end

  # PostgresResource[] raises on a string that is not a well-formed ubid (it
  # falls through to a uuid lookup), so every user-supplied id goes through here.
  def self.find_resource(ubid)
    return ubid if ubid.is_a?(PostgresResource)

    PostgresResource[ubid]
  rescue Sequel::DatabaseError, ArgumentError
    nil
  end

  # The timestamp when the timeline was backed up too recently to bother, else nil.
  def self.fresh_backup_at(tl, min_age_h)
    return nil if min_age_h.nil? || min_age_h.zero?
    started = tl.latest_backup_started_at
    (started && started > Time.now - 60 * 60 * min_age_h) ? started : nil
  end

  # ---------------------------------------------------------------- currency

  # What boot image a replacement for this server would be provisioned with.
  # Mirrors Prog::Postgres::PostgresServerNexus.assemble.
  def self.desired_image(sv)
    pg = sv.resource
    version = (sv.is_representative || pg.read_replica?) ? pg.target_version : pg.version
    arch = sv.vm.arch
    # Identical for every server sharing these, and boot_image hits pg_aws_ami /
    # pg_gce_image each call. flavor and target_version are in the key because
    # metal and GCP branch on them.
    key = [pg.location_id, arch, version, pg.target_version, pg.flavor]
    image_cache.fetch(key) { image_cache[key] = pg.boot_image(version, arch) }
  end

  # true  => running something other than the current image, recycle would upgrade it
  # false => already current, leave alone
  # nil   => cannot tell, never acted on
  def self.stale?(sv)
    # Metal's boot_image is a bare name with no version in it, so string
    # comparison would report every metal server as current. Refuse rather
    # than silently no-op.
    return nil if sv.resource.location.metal?

    sv.vm.boot_image != desired_image(sv)
  rescue => e
    warn "  ! #{sv.ubid} cannot resolve desired image: #{e.class}: #{e.message}"
    nil
  end

  def self.flagged?(sv)
    sv.semaphores.any? { it.name == SEMAPHORE.to_s }
  end

  def self.bypass_pending?(pg)
    pg.semaphores.any? { it.name == "bypass_maintenance_window" }
  end

  # ------------------------------------------------------------------ guards

  # nil when it is safe to flag servers on this resource, else the reason why not.
  def self.blocked(pg)
    return "resource strand at #{pg.strand.label}" unless pg.strand.label == "wait"

    return "converge already running" if converge_running?(pg)

    if pg.servers.count != pg.target_server_count
      return "server count #{pg.servers.count} != target #{pg.target_server_count}"
    end

    busy = (pg.servers.flat_map(&:semaphores) + pg.semaphores).map(&:name).uniq.grep(BUSY)
    return "in flight: #{busy.sort.join(",")}" unless busy.empty?

    if (bad = pg.servers.reject { it.strand.label == "wait" }).any?
      return "servers not at wait: #{bad.map { "#{it.ubid}=#{it.strand.label}" }.join(",")}"
    end

    nil
  end

  # ------------------------------------------------------------------ acting

  def self.flag(sv, dry_run:)
    role = sv.is_representative ? "primary" : "standby"
    if dry_run
      puts format("  DRY   %-27s %-8s %s -> %s", sv.ubid, role, sv.vm.boot_image, desired_image(sv))
    else
      sv.public_send(:"incr_#{SEMAPHORE}")
      puts format("  FLAG  %-27s %-8s incr_%s", sv.ubid, role, SEMAPHORE)
    end
    true
  end

  # Only legitimate when the representative is NOT being recycled: converge then
  # hops straight from wait_for_maintenance_window to prune with no failover, so
  # the window protects nothing. Consumed by prune_servers, so re-set each round.
  # allow_failover: true is only for the primary round, where the representative
  # IS flagged by design - bypassing there means a customer-visible failover
  # outside the window they chose, so it is never a default.
  def self.bypass_window(pg, dry_run:, allow_failover: false)
    pg = find_resource(pg) or return puts("no such resource")
    # No window set means in_maintenance_window? is already true and the gate
    # never blocks, so setting the semaphore does nothing except make
    # bypass_pending? read as a deliberate override.
    if pg.maintenance_window_start_at.nil?
      puts "  --    no maintenance window set, nothing to bypass"
      return false
    end

    if !allow_failover && pg.servers.any? { it.is_representative && flagged?(it) }
      puts "  --    refusing bypass: representative is flagged, failover will happen"
      puts "  --    pass allow_failover: true if that is intended"
      return false
    end
    if dry_run
      puts "  DRY   would incr_bypass_maintenance_window #{pg.ubid}"
    else
      pg.incr_bypass_maintenance_window
      puts "  BYP   incr_bypass_maintenance_window #{pg.ubid}"
    end
    true
  end

  # ------------------------------------------------------------------ backup

  # Trigger a fresh base backup on the resource's own timeline.
  #
  # Uses the take_backup_for_converge semaphore rather than clearing
  # latest_backup_started_at: need_backup? honours it directly, and
  # PostgresTimelineNexus#take_backup decrements it once wal-g reports Succeeded.
  #
  # The nexus naps 20 minutes in `wait`, so without the schedule nudge the backup
  # can sit un-started for that long.
  def self.take_backup(ubid, dry_run: true, nudge: true, min_age_h: MIN_BACKUP_AGE_HOURS)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name}"

    # A read replica's effective_timeline IS the parent's, so backing up here
    # would run wal-g against the parent's leader, not this resource.
    if pg.read_replica?
      return puts("  REFUSE  read replica, shares parent #{pg.parent&.ubid} timeline - back up the parent")
    end

    tl = pg.timeline
    return puts("  REFUSE  timeline #{tl.ubid} has no blob_storage, backups disabled") if tl.blob_storage.nil?
    return puts("  REFUSE  timeline #{tl.ubid} has no leader") if tl.leader.nil?
    return puts("  ALREADY take_backup_for_converge pending on #{tl.ubid}") if tl.take_backup_for_converge_set?

    if (started = fresh_backup_at(tl, min_age_h))
      return puts("  SKIP    backed up #{started} (< #{min_age_h}h ago), pass min_age_h: 0 to force")
    end

    puts "  timeline=#{tl.ubid} leader=#{tl.leader.ubid} last=#{tl.latest_backup_started_at || "never"} " \
         "size_gib=#{tl.latest_backup_size_in_gib || "?"}"
    if dry_run
      puts "  DRY     would incr_take_backup_for_converge #{tl.ubid}#{" + schedule now" if nudge}"
    else
      tl.incr_take_backup_for_converge
      tl.strand.update(schedule: Time.now) if nudge
      puts "  BKP     incr_take_backup_for_converge #{tl.ubid}#{" + scheduled now" if nudge}"
    end
    nil
  end

  def self.backup_status(ubid)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name}"
    print_backup_status(pg)
    nil
  end

  # probe: false keeps this to DB reads only. need_backup? ssh's to the leader to
  # d_check, which is fine for an explicit backup_status call but not for report.
  def self.print_backup_status(pg, probe: true)
    tl = safe_timeline(pg)
    if tl.nil?
      return puts("  timeline=none - orphaned read replica, parent #{pg.parent_id} no longer exists")
    end
    puts "  timeline=#{tl.ubid}#{" (parent #{pg.parent&.ubid} owns it)" if pg.read_replica?}"
    puts "  leader=#{tl.leader&.ubid}"
    puts "  latest_backup_started_at=#{tl.latest_backup_started_at || "never"} " \
         "size_gib=#{tl.latest_backup_size_in_gib || "?"} period_h=#{tl.backup_period_hours}"
    puts "  take_backup_for_converge=#{tl.take_backup_for_converge_set?} " \
         "timeline_strand=#{tl.strand.label} timeline_schedule=#{tl.strand.schedule}"
    return unless probe

    need = begin
      tl.need_backup?
    rescue => e
      "unreachable (#{e.class})"
    end
    puts "  need_backup=#{need}"
  end

  # Bulk fresh backups, to shrink WAL-replay time before a recycle round.
  #
  # limit defaults to 10 rather than nil: unlike the recycle actions, every item
  # here pushes a full basebackup to blob storage, so an unbounded run is a
  # storm. Raise it deliberately.
  #
  # only_stale skips resources already on the latest image - no point pre-warming
  # a backup for a resource you are not going to recycle.
  # min_age_h skips timelines backed up more recently than that.
  def self.bulk_take_backup(ubids: nil, limit: 10, region: nil, only_stale: true,
    min_age_h: MIN_BACKUP_AGE_HOURS, dry_run: true, nudge: true)
    seen_timelines = {}
    picked = 0
    skipped_fresh = 0
    gib = 0
    named = !ubids.nil?

    resolve(ubids, region).each do |pg|
      if pg.read_replica?   # shares the parent's timeline
        puts "SKIP  #{pg.ubid} read replica, back up parent #{pg.parent&.ubid}" if named
        next
      end
      if only_stale && pg.servers.none? { stale?(it) }
        puts "SKIP  #{pg.ubid} already on latest image (only_stale: false to override)" if named
        next
      end

      tl = pg.timeline
      if tl.nil? || tl.blob_storage.nil? || tl.leader.nil?
        puts "SKIP  #{pg.ubid} timeline missing, no blob_storage, or no leader" if named
        next
      end
      if tl.take_backup_for_converge_set?
        puts "SKIP  #{pg.ubid} backup already pending on #{tl.ubid}" if named
        next
      end
      if seen_timelines[tl.id]   # never flag one timeline twice in a round
        puts "SKIP  #{pg.ubid} timeline #{tl.ubid} already triggered this round" if named
        next
      end

      if (started = fresh_backup_at(tl, min_age_h))
        skipped_fresh += 1
        puts "SKIP  #{pg.ubid} backed up #{started} (< #{min_age_h}h ago)" if named
        next
      end

      seen_timelines[tl.id] = true
      size = tl.latest_backup_size_in_gib
      gib += size if size
      picked += 1

      puts format("%-27s %-24s tl=%s last=%s size_gib=%s",
        pg.ubid, pg.name.to_s[0, 24], tl.ubid,
        tl.latest_backup_started_at || "never", size || "?")
      unless dry_run
        tl.incr_take_backup_for_converge
        tl.strand.update(schedule: Time.now) if nudge
      end

      break if limit && picked >= limit
    end

    puts "-- #{picked} timeline(s) #{"would be " if dry_run}triggered, ~#{gib} GiB of basebackup"
    puts "-- #{skipped_fresh} skipped: backed up < #{min_age_h}h ago" if skipped_fresh > 0
    puts "-- limit=#{limit.inspect} reached, re-run for more" if limit && picked >= limit
    nil
  end

  # ------------------------------------------------------------------ scopes

  # A resource's strand shares its id, so a `destroy` semaphore on that strand id
  # means the resource is going away.
  def self.live_resources
    PostgresResource
      .exclude(id: Semaphore.where(name: "destroy").select(:strand_id))
      .eager(*EAGER).all
  end

  def self.stale_servers(pg)
    pg.servers.select { stale?(it) && !flagged?(it) }
  end

  # Working set for a bulk action.
  #   ubids: nil  -> every live resource, DB order
  #   ubids: [..] -> exactly those, in the order given, so the "largest first"
  #                  list from the Prometheus size query can be pasted straight in
  # Unknown or already-destroying ubids are reported, never silently dropped.
  def self.resolve(ubids, region)
    list = if ubids.nil?
      live_resources
    else
      destroying = Semaphore.where(name: "destroy").select_map(:strand_id)
      # eager-load the named set in one pass, then look up from that
      uuids = Array(ubids).filter_map { |u|
        begin
          UBID.to_uuid(u.to_s)
        rescue
          nil
        end
      }
      by_id = PostgresResource.where(id: uuids).eager(*EAGER).all.to_h { [it.id, it] }
      Array(ubids).filter_map do |u|
        pg = by_id[begin
          UBID.to_uuid(u.to_s)
        rescue
          nil
        end] || find_resource(u)
        if pg.nil?
          puts "SKIP  #{u} no such resource"
        elsif destroying.include?(pg.id)
          puts "SKIP  #{pg.ubid} being destroyed"
        else
          pg
        end
      end
    end
    region ? list.select { it.location.name == region } : list
  end

  # ------------------------------------------------------------------- modes

  # 1. Whole resource: every stale server, primary included. One converge cycle,
  #    one planned failover, peak footprint 2x.
  def self.resource_all(ubid, dry_run: true, bypass: false)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type})"
    if (why = blocked(pg))
      return puts("  SKIP  #{why}")
    end

    targets = stale_servers(pg)
    return puts("  OK    all servers already current") if targets.empty?

    targets.each { flag(it, dry_run:) }
    bypass_window(pg, dry_run:) if bypass
    nil
  end

  # 2. One standby at a time. Flags a single stale standby; re-run after it
  #    converges. Correct default for ha_type=sync: synchronous_standby_names is
  #    ANY 1 over the ready standbys, and prune_servers does not order the
  #    primary's reconfigure before the old standbys are destroyed, so dropping
  #    both at once can stall commits.
  def self.next_standby(ubid, dry_run: true, bypass: true)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type})"
    if (why = blocked(pg))
      return puts("  SKIP  #{why}")
    end

    sv = stale_servers(pg).reject(&:is_representative).min_by(&:created_at)
    return puts("  OK    no stale standby left, primary is next") if sv.nil?

    flag(sv, dry_run:)
    bypass_window(pg, dry_run:) if bypass
    nil
  end

  # 3. Primary. Refuses while any standby is still stale, so the failover lands
  #    on an already-current standby.
  def self.primary(ubid, dry_run: true, bypass: false)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type})"
    if (why = blocked(pg))
      return puts("  SKIP  #{why}")
    end

    if (left = pg.servers.count { !it.is_representative && stale?(it) }) > 0
      return puts("  SKIP  #{left} standby(s) still stale, run next_standby first")
    end

    rep = pg.representative_server
    return puts("  OK    primary already current") unless stale?(rep)

    ready = pg.servers.count { !it.is_representative && it.strand.label == "wait" }
    if pg.ha_type != PostgresResource::HaType::NONE && ready.zero?
      return puts("  SKIP  no standby at wait to fail over to")
    end

    flag(rep, dry_run:)
    bypass_window(pg, dry_run:, allow_failover: true) if bypass
    nil
  end

  # 4. Bulk standbys. per_resource: :all (default) flags every stale standby of
  #    each resource in one round; pass an integer to serialise instead.
  #
  #    :all is safe for synchronous commit. A new standby only reaches `wait`
  #    after wait_synchronization confirms the primary reports it as
  #    quorum/sync (postgres_server_nexus.rb:601), and prune_servers only runs
  #    once the new servers are at `wait` - so the primary's ANY 1 list always
  #    contains them before the old ones are destroyed.
  #
  #    The tradeoff is burst, not correctness: :all provisions every replacement
  #    at once (5 servers peak on sync HA, 2 concurrent basebackup restores)
  #    against half the rounds and half the maintenance-window waits. Pass
  #    per_resource: 1 for large resources where concurrent restores would
  #    contend for region bandwidth.
  def self.bulk_standbys(ubids: nil, limit: nil, region: nil, per_resource: :all,
    dry_run: true, bypass: true)
    n = 0
    named = !ubids.nil?   # an explicitly named resource always explains itself
    resolve(ubids, region).each do |pg|
      if pg.read_replica?
        puts "SKIP  #{pg.ubid} read replica, use bulk_read_replicas" if named
        next
      end
      next if (why = blocked(pg))&.tap { puts "SKIP  #{pg.ubid} #{why}" }

      cands = stale_servers(pg).reject(&:is_representative).sort_by(&:created_at)
      cands = cands.take(per_resource) unless per_resource == :all
      if cands.empty?
        puts "SKIP  #{pg.ubid} no stale unflagged standby" if named
        next
      end

      puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type})"
      cands.each { flag(it, dry_run:) }
      bypass_window(pg, dry_run:) if bypass
      n += 1
      break if limit && n >= limit
    end
    puts "-- #{n} resource(s) #{"would be " if dry_run}touched"
    puts "-- limit=#{limit.inspect} reached, re-run for more" if limit && n >= limit
    nil
  end

  # Bulk primaries. LAST phase: skipped while any of this resource's standbys or
  #    read replicas is still stale, so every WAL consumer is on the new binaries
  #    before the primary is, and the planned failover lands on a current server.
  #
  #    bypass: defaults to false - this is the round that actually fails over,
  #    so the customer maintenance window applies unless you opt out.
  def self.bulk_primaries(ubids: nil, limit: nil, region: nil, dry_run: true, bypass: false)
    n = 0
    named = !ubids.nil?
    resolve(ubids, region).each do |pg|
      if pg.read_replica?
        puts "SKIP  #{pg.ubid} read replica, use bulk_read_replicas" if named
        next
      end
      next if (why = blocked(pg))&.tap { puts "SKIP  #{pg.ubid} #{why}" }

      if (left = pg.servers.count { !it.is_representative && stale?(it) }) > 0
        puts "SKIP  #{pg.ubid} #{left} standby(s) still stale, finish bulk_standbys first"
        next
      end

      # Read replicas replay this primary's WAL, so they must be on the new
      # binaries first - see bulk_read_replicas.
      rr = pg.read_replicas.select { |r| r.servers.any? { stale?(it) } }
      if rr.any?
        puts "SKIP  #{pg.ubid} #{rr.size} read replica(s) still stale, finish bulk_read_replicas first"
        next
      end

      rep = pg.representative_server
      unless stale?(rep)
        puts "SKIP  #{pg.ubid} primary already on latest image" if named
        next
      end

      if pg.ha_type != PostgresResource::HaType::NONE &&
          pg.servers.count { !it.is_representative && it.strand.label == "wait" }.zero?
        puts "SKIP  #{pg.ubid} no standby at wait to fail over to"
        next
      end

      puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type}, " \
           "window=#{pg.maintenance_window_start_at || "none"})"
      flag(rep, dry_run:)
      bypass_window(pg, dry_run:, allow_failover: true) if bypass
      n += 1
      break if limit && n >= limit
    end
    puts "-- #{n} primary(ies) #{"would be " if dry_run}flagged"
    puts "-- limit=#{limit.inspect} reached, re-run for more" if limit && n >= limit
    nil
  end

  # Bulk whole-resource: flag every stale server including the primary, so one
  # converge cycle replaces the lot. Still only ONE planned failover per
  # resource - converge does one regardless - so combining costs no extra blips.
  #
  # Trades a checkpoint for speed. Standbys-first leaves the old primary serving
  # while you watch the replacements come up; here every server of the resource
  # moves to the new image at once, the failover lands on a server that has
  # never carried traffic, and peak footprint is 2x with target_server_count
  # concurrent basebackup restores. Prefer it for the small tail once the image
  # is proven, not for the first cohort or anything large.
  def self.bulk_resource_all(ubids: nil, limit: nil, region: nil, dry_run: true, bypass: false)
    n = 0
    named = !ubids.nil?
    resolve(ubids, region).each do |pg|
      if pg.read_replica?
        puts "SKIP  #{pg.ubid} read replica, use bulk_read_replicas" if named
        next
      end
      next if (why = blocked(pg))&.tap { puts "SKIP  #{pg.ubid} #{why}" }

      # This flags the primary, so the same WAL-consumer ordering applies as in
      # bulk_primaries: replicas must be on the new binaries first.
      rr = pg.read_replicas.select { |r| r.servers.any? { stale?(it) } }
      if rr.any?
        puts "SKIP  #{pg.ubid} #{rr.size} read replica(s) still stale, finish bulk_read_replicas first"
        next
      end

      targets = stale_servers(pg)
      if targets.empty?
        puts "SKIP  #{pg.ubid} nothing stale and unflagged" if named
        next
      end

      puts "#{pg.ubid} #{pg.name} (#{pg.location.name}, ha=#{pg.ha_type}, " \
           "window=#{pg.maintenance_window_start_at || "none"})"
      targets.each { flag(it, dry_run:) }
      bypass_window(pg, dry_run:, allow_failover: true) if bypass
      n += 1
      break if limit && n >= limit
    end
    puts "-- #{n} resource(s) #{"would be " if dry_run}fully flagged"
    puts "-- limit=#{limit.inspect} reached, re-run for more" if limit && n >= limit
    nil
  end

  # Read replicas, in bulk. Run these BEFORE the parents' primaries: a replica
  # replays WAL from its parent, and upstream policy is to update WAL consumers
  # first, since "a new minor release is more likely to be able to read WAL files
  # from a previous minor release than vice versa" (PostgreSQL docs, Upgrading
  # Primary and Standby Servers). RDS states the same rule for minor upgrades.
  #
  # A replica's converge can trigger take_backup_for_converge on the PARENT's
  # timeline, so run a backup pass first rather than letting it fire mid-round.
  def self.bulk_read_replicas(ubids: nil, limit: nil, region: nil, dry_run: true)
    n = 0
    named = !ubids.nil?
    resolve(ubids, region).each do |pg|
      unless pg.read_replica?
        puts "SKIP  #{pg.ubid} not a read replica" if named
        next
      end
      next if (why = blocked(pg))&.tap { puts "SKIP  #{pg.ubid} #{why}" }

      targets = stale_servers(pg)
      if targets.empty?
        puts "SKIP  #{pg.ubid} no stale unflagged server" if named
        next
      end

      puts "#{pg.ubid} #{pg.name} (replica of #{pg.parent&.ubid}, #{pg.location.name})"
      targets.each { flag(it, dry_run:) }
      n += 1
      break if limit && n >= limit
    end
    puts "-- #{n} replica(s) #{"would be " if dry_run}touched"
    puts "-- limit=#{limit.inspect} reached, re-run for more" if limit && n >= limit
    nil
  end

  # ------------------------------------------------------------------ polling

  # A read replica reports its PARENT's timeline. If the parent row is gone the
  # replica is orphaned - read_replica? only checks parent_id, not that the
  # parent still exists - so there is no timeline to report.
  def self.safe_timeline(pg)
    pg.read_replica? ? pg.parent&.timeline : pg.timeline
  end

  # Work underway on this resource: a server carrying the recycle semaphore, a
  # converge child running, or a replacement already provisioned (server count
  # above target). Distinguishes "mid-rollout" from "not started".
  def self.in_progress?(pg)
    return true if pg.servers.any? { flagged?(it) }
    return true if pg.servers.count != pg.target_server_count

    !pg.strand.children_dataset.where(prog: "Postgres::ConvergePostgresResource").empty?
  end

  # Compact backup state for the status table: "pending" while a backup is
  # requested but not finished, else the age of the last one.
  def self.backup_age(pg)
    tl = safe_timeline(pg)
    return "orphaned" if tl.nil?
    return "pending" if tl.take_backup_for_converge_set?

    started = tl.latest_backup_started_at
    return "never" if started.nil?

    # minutes under an hour: polling a backup phase, everything of interest is
    # fresh and "0.0h" for every row tells you nothing.
    secs = Time.now - started
    (secs < 3600) ? "#{(secs / 60).round}m" : "#{(secs / 3600.0).round(1)}h"
  end

  # Row filter for the report views.
  #   nil / :all      every resource
  #   :not_upgraded   anything not fully on the latest image (pending + in progress)
  #   :pending        not started
  #   :in_progress    mid-rollout
  #   :upgraded       done
  ONLY = %i[all not_upgraded pending in_progress upgraded].freeze

  def self.show_row?(only, upgraded, in_progress)
    case only
    when nil, :all then true
    when :not_upgraded then !upgraded
    when :pending then !upgraded && !in_progress
    when :in_progress then in_progress
    when :upgraded then upgraded
    else raise ArgumentError, "only: must be one of #{ONLY.inspect}, got #{only.inspect}"
    end
  end

  # One compact line per resource. Returns true when everything in scope is on
  # the latest image, so it doubles as a loop condition.
  def self.status(ubids = nil, region: nil, only: nil)
    reset_cache!
    rows = resolve(ubids, region)
    prefetch_converge(rows)
    done = 0
    shown = 0
    puts "  resource                    name                   upgrade_state   ha       backup    blocked"
    rows.each do |pg|
      s = pg.servers.map { stale?(it) }
      # not s.any? - every element is false when fully upgraded, and Array#any?
      # without a block tests element truthiness, not emptiness.
      ok = !s.empty? && s.none?
      done += 1 if ok
      prog = !ok && in_progress?(pg)
      # totals stay over the whole scope; only the printed rows are filtered
      next unless show_row?(only, ok, prog)

      shown += 1
      state = if ok
        "UPGRADED"
      else
        "#{prog ? "IN PROGRESS" : "PENDING"} #{s.count { |v| !v }}/#{s.size}"
      end
      puts format("  %-27s %-22s %-15s %-8s %-9s %s",
        pg.ubid, pg.name.to_s[0, 22],
        state,
        pg.read_replica? ? "replica" : pg.ha_type,
        backup_age(pg),
        blocked(pg) || "")
    end
    puts "-- #{done}/#{rows.size} upgraded#{" (#{shown} shown for only: #{only.inspect})" if only}"
    done == rows.size
  end

  # Whether a single phase has nothing left to do. Each action has its own
  # terminal condition - "every server on the latest image" is only true after
  # the LAST phase, so it cannot be used to decide when one phase is finished.
  def self.phase_done?(action, ubids)
    pgs = Array(ubids).filter_map { find_resource(it) }
    mains = pgs.reject { it.read_replica? }
    case action.to_sym
    when :bulk_take_backup
      mains.none? { it.timeline&.take_backup_for_converge_set? }
    when :bulk_standbys
      mains.flat_map(&:servers).reject(&:is_representative).none? { stale?(it) }
    when :bulk_primaries
      mains.filter_map(&:representative_server).none? { stale?(it) }
    when :bulk_resource_all
      mains.flat_map(&:servers).none? { stale?(it) }
    when :bulk_read_replicas
      pgs.select { it.read_replica? }.flat_map(&:servers).none? { stale?(it) }
    else
      status(ubids)
    end
  end

  # Flag, wait, repeat until the scope is drained. Blocks the pry session for as
  # long as the rounds take, so for a long wave prefer running batches by hand -
  # every action is idempotent, so re-running is the continuation mechanism.
  #
  # action: accepts one symbol, or a list run serially - each phase is drained
  # before the next starts, and a phase that fails to drain stops the sequence.
  #
  #   AmiRecycle.drain(ubids: WAVE, action: :bulk_standbys, dry_run: false)
  #   AmiRecycle.drain(ubids: WAVE, dry_run: false, action:                # serial phases
  #     %i[bulk_take_backup bulk_standbys bulk_read_replicas bulk_primaries])
  #   AmiRecycle.drain(ubids: WAVE, dry_run: false, action:
  #     %i[bulk_take_backup bulk_standbys bulk_read_replicas bulk_primaries])
  def self.drain(ubids:, action: :bulk_standbys, batch: nil, sleep_s: 60,
    max_rounds: 60, dry_run: true, **opts)
    phases = Array(action)
    phases.each_with_index do |a, n|
      puts "#{"=" * 8} phase #{n + 1}/#{phases.size}: #{a} #{"=" * 8}" if phases.size > 1
      next if drain_phase(a, ubids, batch, sleep_s, max_rounds, dry_run, **opts)

      puts "-- #{a} did not drain, stopping"
      return false
    end
    status(ubids)
  end

  def self.drain_phase(action, ubids, batch, sleep_s, max_rounds, dry_run, **opts)
    max_rounds.times do |i|
      puts "== #{action} round #{i + 1} =="
      send(action, ubids:, limit: batch, dry_run:, **opts)
      return true if phase_done?(action, ubids)
      # A dry run changes nothing, so looping would spin forever.
      return false if dry_run

      sleep sleep_s unless i == max_rounds - 1
    end
    puts "-- max_rounds reached, #{action} not drained"
    false
  end

  # ------------------------------------------------------------------ report

  # AmiRecycle.report                          -> fleet summary counts
  # AmiRecycle.report("pgxxx")                 -> per-server verdict for one resource
  # AmiRecycle.report(%w[pgaaa pgbbb])         -> same, one block per resource, in order
  # AmiRecycle.report(WAVE, compact: true)     -> one line per resource (same as status)
  def self.report(ubids = nil, region: nil, compact: false, only: nil)
    reset_cache!
    return status(ubids, region:, only:) if compact

    if ubids
      shown = 0
      Array(ubids).each do |u|
        if only && (pg = find_resource(u))
          st = pg.servers.map { stale?(it) }
          ok = !st.empty? && st.none?
          next unless show_row?(only, ok, !ok && in_progress?(pg))
        end
        puts if shown > 0
        shown += 1
        report_resource(u)
      end
      puts "-- #{shown} shown for only: #{only.inspect}" if only
      return nil
    end

    counts = Hash.new(0)
    total = 0
    unflagged_stale = 0
    res_done = res_prog = res_pend = 0
    rows = live_resources
    prefetch_converge(rows)
    rows.each do |pg|
      next if region && pg.location.name != region
      replica = !!pg.read_replica?
      st = pg.servers.map { stale?(it) }
      if !st.empty? && st.none?
        res_done += 1
      elsif in_progress?(pg)
        res_prog += 1
      else
        res_pend += 1
      end
      pg.servers.each do |sv|
        s = stale?(sv)
        state = if s.nil?
          "unknown"
        else
          (s ? "old" : "latest")
        end
        counts[[state, sv.is_representative ? "primary" : "standby", replica]] += 1
        total += 1
        unflagged_stale += 1 if s && !flagged?(sv)
      end
    end

    puts "upgrade_state role     replica  servers"
    counts.sort_by { |k, _| k.map(&:to_s) }.each do |(state, role, replica), n|
      puts format("%-13s %-8s %-8s %d", state, role, replica.to_s, n)
    end
    puts "-- #{unflagged_stale} old and unflagged of #{total} servers"
    puts "-- resources: #{res_done} upgraded, #{res_prog} in progress, #{res_pend} pending"
    nil
  end

  def self.report_resource(ubid)
    pg = find_resource(ubid) or return puts("no such resource #{ubid}")
    puts "#{pg.ubid} #{pg.name}"
    puts "  #{pg.location.name} (#{pg.location.provider}) ha=#{pg.ha_type} " \
         "replica=#{!!pg.read_replica?}"
    puts "  blocked=#{blocked(pg).inspect}"
    mw = pg.maintenance_window_start_at
    puts "  window=#{mw ? "#{mw}:00 UTC mask=#{pg.maintenance_window_days_bitmask}" : "none (never gated)"} " \
         "in_window=#{pg.in_maintenance_window?} bypass_pending=#{bypass_pending?(pg)}"
    print_backup_status(pg, probe: false)

    states = pg.servers.sort_by { |sv| sv.is_representative ? 0 : 1 }.map do |sv|
      s = stale?(sv)
      image = if s
        desired = begin
          desired_image(sv)
        rescue => e
          "unresolved (#{e.class})"
        end
        "#{sv.vm.boot_image} -> #{desired}"
      else
        sv.vm.boot_image
      end
      puts format("  %-8s %-27s %-7s %-13s %s%s",
        sv.is_representative ? "primary" : "standby",
        sv.ubid,
        if s.nil?
          "unknown"
        else
          (s ? "old" : "latest")
        end,
        sv.strand.label,
        image,
        flagged?(sv) ? "  [#{SEMAPHORE} set]" : "")
      s
    end

    verdict = if states.any?(&:nil?)
      "UNKNOWN (metal, or image could not be resolved)"
    elsif states.none?
      "UPGRADED"
    elsif in_progress?(pg)
      "IN PROGRESS (#{states.count { |s| !s }}/#{states.size} servers on latest image)"
    elsif states.all?
      "NOT UPGRADED"
    else
      "PARTIAL (#{states.count { |s| !s }}/#{states.size} servers on latest image)"
    end
    puts "  => #{verdict}"
    nil
  end
end
