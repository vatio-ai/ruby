# frozen_string_literal: true

require "json"
require "time"

require_relative "identity"
require_relative "server/config"
require_relative "server/errors"
require_relative "server/message"
require_relative "server/template"
require_relative "server/transport"
require_relative "server/client"
require_relative "server/webhook"
require_relative "server/webhook_receiver"
require_relative "server/job"
require_relative "server/async_tool"

module Vatio
  # The part of this gem that talks to Vatio, and only if you ask for it:
  # `require "vatio/identity"` never loads it, so signing a token for the
  # widget still makes no network call at all.
  #
  # Your backend calls the server API with a server key (`vsk_`) to have the
  # agent write to someone first -- an order that shipped, an appointment
  # tomorrow -- and hears back through a signed webhook. And it reports on
  # the jobs its async tools started (Job, AsyncTool), which needs no key.
  #
  #   require "vatio/server"
  #
  #   Vatio::Server.configure do |c|
  #     c.server_key = ENV["VATIO_SERVER_KEY"]
  #     c.workspace  = "acme"          # defaults to Vatio::Identity's audience
  #   end
  #
  #   Vatio::Server.publish_event(
  #     to: "+56912345678",
  #     event: "Order #1042 shipped today with Starken, tracking 99812.",
  #     key: "order-1042-shipped", required: true
  #   )
  #
  #   Vatio::Server.send_message(to: "+56912345678", template: shipped.with_params("Ana", "#1042"))
  #
  #   # A signed-in user of your app: the agent writes in their conversation
  #   # there, and your webhook hears message.sent to send the push.
  #   Vatio::Server.publish_event(to: { user: "42" }, event: "Their plan is published.", required: true)
  module Server
    # Long enough for the person to answer tomorrow and still be signed in
    # when they do -- the token is what lets a private tool run on their
    # reply -- and short enough that a conversation nobody came back to does
    # not stay signed in for good.
    IDENTITY_TTL = 48 * 3600

    class << self
      attr_writer :transport

      def config
        @config ||= Config.new
      end

      def configure
        yield config
        config
      end

      # Net::HTTP unless swapped, which is what Vatio::Server::Testing does.
      def transport
        @transport ||= Transport.new
      end

      # A client for the configured key. Build your own with
      # `Client.new(server_key:, workspace:)` to use two keys at once -- a
      # preview key in staging next to the live one, say.
      def client
        Client.new(config)
      end

      def send_message(**options) = client.send_message(**options)
      def publish_event(**options) = client.publish_event(**options)
      def schedule_message(**options) = client.schedule_message(**options)
      def cancel_message(id = nil, key: nil) = client.cancel_message(id, key: key)
      def cancel_event(id = nil, key: nil) = client.cancel_event(id, key: key)
      def message_status(id) = client.message_status(id)
      def messages(**filters) = client.messages(**filters)
      def templates = client.templates
      def instagram_comments(**filters) = client.instagram_comments(**filters)
      def identity_for(**options) = client.identity_for(**options)
    end
  end
end

# Only where there is a queue to put it on. Autoloaded rather than required:
# in a Rails app ActiveJob::Base itself loads lazily, and the job is often
# first named from a controller, before any job class has been. Without
# ActiveJob loaded yet, `on_load` defines it when it is.
if defined?(ActiveJob)
  Vatio::Server.autoload(:SendMessageJob, File.expand_path("server/send_message_job", __dir__))
elsif defined?(ActiveSupport) && ActiveSupport.respond_to?(:on_load)
  ActiveSupport.on_load(:active_job) { require_relative "server/send_message_job" }
end
# So a Job can be an ActiveJob argument. Once ActiveJob::Base loads, which in
# a Rails app is after this file and runs this at once if it already has.
if defined?(ActiveSupport) && ActiveSupport.respond_to?(:on_load)
  ActiveSupport.on_load(:active_job) { require_relative "server/job_serializer" }
end
