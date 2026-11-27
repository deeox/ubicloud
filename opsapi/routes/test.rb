# frozen_string_literal: true

# Routes that exist only in the test environment, for the specs of the
# authorization rules in Opsapi::App. The ones that must never run raise.
# simplecov:disable
class Opsapi::App
  if Config.test?
    # These routes are not in openapi.yml.
    prepend(Module.new do
      def validate_request
        super unless @openapi_exempt
      end
    end)

    hash_branch("test") do |r|
      @openapi_exempt = true

      r.on "not-in-openapi" do
        @openapi_exempt = false

        r.get true, groups: [:support] do
          raise "ran a route that is not in openapi.yml"
        end
      end

      r.get "open", groups: [:support] do
        {ok: true}
      end

      r.get "admin-only", groups: [:admin] do
        {ok: true}
      end

      r.get "unknown-group", groups: [:nobody] do
        raise "ran a route with an unknown group"
      end

      r.get "error", groups: [:support] do
        raise "test error"
      end

      r.get "bug", groups: [:support] do
        raise "bug in a route"
      end

      r.get "no-groups" do
        raise "ran a route without groups"
      end

      r.post "empty-groups", groups: [] do
        raise "ran a route with an empty group list"
      end

      r.is "not-a-verb-block" do
        {leak: true}
      end

      r.on "halts" do
        r.halt [200, {"content-type" => "text/plain"}, ["leak"]]
      end

      r.on "not-found-before-groups" do
        check_found_object(nil)
      end

      r.get "misspelled-groups", group: [:support] do
        raise "ran a route whose groups key is misspelled"
      end
    end
  end
end
# simplecov:enable
