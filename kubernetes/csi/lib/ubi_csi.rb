# frozen_string_literal: true

require "grpc"
require "csi_pb"
require "csi_services_pb"

module Csi
<<<<<<< HEAD
  VERSION = "0.15.0"
=======
  VERSION = "0.16.0"
>>>>>>> b5e06e408caf8077d9736e27862569556a387ea6
end

require_relative "ubi_csi/identity_service"
require_relative "ubi_csi/node_service"
require_relative "ubi_csi/capacity_manager"
require_relative "ubi_csi/controller_service"
