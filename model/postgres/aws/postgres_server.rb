# frozen_string_literal: true

require "aws-sdk-iam"

class PostgresServer < Sequel::Model
  module Aws
    private

    def aws_add_provider_configs(configs)
      configs[:log_connections] = "on"
      configs[:log_disconnections] = "on"
    end

    def aws_refresh_walg_blob_storage_credentials
      # nothing
    end

    def aws_open_session_failure_page_threshold
      MonitorableResource::OPEN_SESSION_FAILURE_PAGE_THRESHOLD
    end

    def aws_storage_device_paths
      # Sort whole block devices by size and drop the smallest (EBS boot, fixed
      # at 16 GiB). Remaining devices are instance-store NVMes — the disks we
      # RAID for data.
      vm.sshable.cmd("lsblk -b -d -n -e 7 -o NAME,SIZE | sort -n -k2 | tail -n +2 | awk '{print \"/dev/\"$1}'").strip.split
    end

    def aws_attach_s3_policy_if_needed
      if Config.aws_postgres_iam_access && vm.aws_instance.iam_role
        return _aws_attach_cross_region_s3_policy if vm.location_id != timeline.location_id

        client.attach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn: timeline.aws_s3_policy_arn)
        _aws_detach_parent_s3_policy
      end
    end

    # The role is in another account than the bucket, so it needs a grant on both sides.
    def _aws_attach_cross_region_s3_policy
      iam_client = vm.location.location_credential_aws.iam_client
      policy_name = _aws_cross_region_s3_policy_name(timeline)
      begin
        iam_client.create_policy(policy_name:, policy_document: timeline.download_blob_storage_policy.to_json, tags: Util.aws_tags(policy_name))
      rescue ::Aws::IAM::Errors::EntityAlreadyExists
      end
      iam_client.attach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn: _aws_cross_region_s3_policy_arn(timeline))
      timeline.refresh_aws_bucket_policy
    end

    def _aws_cross_region_s3_policy_name(tl)
      "#{vm.name}-#{tl.ubid}"
    end

    def _aws_cross_region_s3_policy_arn(tl)
      "arn:aws:iam::#{vm.location.location_credential_aws.aws_iam_account_id}:policy/#{_aws_cross_region_s3_policy_name(tl)}"
    end

    def _aws_detach_parent_s3_policy
      client.detach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn: timeline.parent.aws_s3_policy_arn) if timeline.parent
    rescue ::Aws::IAM::Errors::NoSuchEntity
    end

    # A same-region policy dies with the VM's role. VM cleanup only detaches,
    # so the cross-region one is deleted here.
    def aws_detach_s3_policy(detached_timeline)
      return if vm.location_id == detached_timeline.location_id || !vm.aws_instance&.iam_role

      iam_client = vm.location.location_credential_aws.iam_client
      policy_arn = _aws_cross_region_s3_policy_arn(detached_timeline)
      begin
        iam_client.detach_role_policy(role_name: vm.aws_instance.iam_role, policy_arn:)
      rescue ::Aws::IAM::Errors::NoSuchEntity
      end
      begin
        iam_client.delete_policy(policy_arn:)
      rescue ::Aws::IAM::Errors::NoSuchEntity
      end
      detached_timeline.refresh_aws_bucket_policy(except: self)
    end

    def aws_increment_s3_new_timeline
      incr_configure_s3_new_timeline
    end

    def client
      @client ||= timeline.location.location_credential_aws.iam_client
    end
  end
end
