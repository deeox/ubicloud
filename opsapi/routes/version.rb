# frozen_string_literal: true

class Opsapi::App
  hash_branch("version") do |r|
    r.get true, groups: %i[admin support readonly] do
      {commit: Config.git_commit_hash}
    end
  end
end
