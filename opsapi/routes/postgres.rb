# frozen_string_literal: true

class Opsapi::App
  hash_branch("postgres") do |r|
    r.get true, groups: %i[admin support readonly] do
      postgres_list
    end

    r.get :ubid, groups: %i[admin support readonly] do |ubid|
      postgres_get(ubid)
    end
  end
end
