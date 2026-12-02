# frozen_string_literal: true

class Opsapi::App
  hash_branch("openapi") do |r|
    r.get true, groups: %i[admin support readonly] do
      response["content-type"] = "application/yaml"
      OPENAPI_YAML
    end
  end
end
