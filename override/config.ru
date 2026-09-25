# frozen_string_literal: true

# Additive entry point, not an Overrider replacement: the upstream config.ru is
# still parsed below and this only wraps the app it returns. It must be parsed
# before MetricsListenerMiddleware is referenced, since the loader that defines
# the constant runs inside config.ru.
app = Rack::Builder.parse_file(File.expand_path("../config.ru", __dir__))
run MetricsListenerMiddleware.new(app)
