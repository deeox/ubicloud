# frozen_string_literal: true

class Opsapi::App
  hash_branch("object") do |r|
    r.get :ubid, groups: %i[admin support] do |ubid|
      object_get(ubid)
    end
  end
end
