# frozen_string_literal: true

require "jwt"
require "uri"

require_relative "../server"

module Vatio
  module Server
    # For your own test suite: no network, no key, and a record of what your
    # code asked Vatio to send.
    #
    #   require "vatio/server/testing"
    #
    #   setup { Vatio::Server::Testing.fake! }
    #   teardown { Vatio::Server::Testing.real! }
    #
    #   Order.ship!(order)
    #   sent = Vatio::Server::Testing.messages.last
    #   assert_equal "+56912345678", sent.to
    #   assert_equal "order-1042-shipped", sent.external_ref
    #
    #   Vatio::Server::Testing.fail_next!(:outside_window)
    #   assert_raises(Vatio::Server::OutsideWindow) { Order.remind!(order) }
    #
    # The fake answers as the API does -- 202 and a queued message, 200 and
    # the same message for an idempotency key it has seen, Conflict for one
    # reused with a different request -- through the same parsing and error
    # mapping as a real response, so what your code rescues is what it will
    # rescue in production. It assumes the 24-hour window is open; set
    # `window_open = false` and a message without a template raises
    # OutsideWindow, as it would.
    module Testing
      # A request to send, as the fake received it. `subject` and `claims`
      # are read back out of the identity token, unverified.
      Recorded = Struct.new(
        :id, :to, :text, :template, :external_ref, :idempotency_key, :identity, :subject, :claims, :mode,
        :channel, :comment_id, :brief,
        keyword_init: true
      )

      # Status and code for the refusals `fail_next!` knows by name. Any
      # other code is a 422, unless you pass `status:`.
      FAILURES = {
        "outside_window" => 422, "opted_out" => 409, "human_takeover" => 409, "handoff_pending" => 409,
        "template_required" => 422, "template_not_found" => 422, "template_not_approved" => 422,
        "template_params" => 422, "content_required" => 422, "text_too_long" => 422, "key_in_use" => 409,
        "message_not_scheduled" => 409,
        "invalid_recipient" => 422, "not_a_test_phone" => 422, "identity_not_configured" => 422,
        "invalid_identity" => 422, "whatsapp_not_connected" => 409, "whatsapp_paused" => 409,
        "whatsapp_number_unhealthy" => 409,
        "idempotency_conflict" => 409, "identity_conflict" => 409, "invalid_key" => 401,
        "workspace_forbidden" => 403, "not_found" => 404, "rate_limited" => 429, "unavailable" => 503,
        "instagram_not_connected" => 409, "unknown_recipient" => 422, "templates_not_supported" => 422,
        "not_a_test_account" => 422, "comment_not_found" => 404, "comment_reply_expired" => 422,
        "comment_already_replied" => 409, "comment_recipient_mismatch" => 422, "comments_not_enabled" => 409,
        "comments_need_live_key" => 409, "job_closed" => 409, "unknown_job" => 404, "result_too_large" => 413
      }.freeze

      # A job's callback, as the fake received it: `kind` is :progress or
      # :result, and `body` what was posted.
      Callback = Struct.new(:job_id, :kind, :body, keyword_init: true) do
        def result? = kind == :result
        def progress? = kind == :progress
      end

      # `fail_next!(:timeout)` and `fail_next!(:network_error)` raise in the
      # transport, as a socket would, rather than answering at all.
      NETWORK_FAILURES = %w[timeout network_error].freeze

      class << self
        attr_writer :templates, :window_open, :instagram_comments

        # Swaps the transport for the in-memory one, and fills a key and a
        # workspace if the suite has none, so no test needs a real `vsk_`.
        # With a block, puts everything back afterwards.
        def fake!
          unless faking?
            @previous = { transport: Server.instance_variable_get(:@transport),
                          server_key: Server.config.server_key,
                          workspace: Server.config.instance_variable_get(:@workspace) }
            Server.config.server_key = "vsk_test_fake" if Server.config.server_key.to_s.strip.empty?
            Server.config.workspace = "test" if Server.config.workspace.nil?
            Server.transport = FakeTransport.new
            @previous[:sleeper] = Job.instance_variable_get(:@sleeper)
            Job.sleeper = ->(_seconds) { }
          end
          reset!
          return self unless block_given?

          begin
            yield
          ensure
            real!
          end
        end

        def real!
          return unless faking?

          Server.transport = @previous[:transport]
          Job.sleeper = @previous[:sleeper]
          Server.config.server_key = @previous[:server_key]
          Server.config.workspace = @previous[:workspace]
          @previous = nil
        end

        def faking? = Server.instance_variable_get(:@transport).is_a?(FakeTransport)

        # Forgets what was sent and any pending failure; templates and the
        # window go back to their defaults.
        def reset!
          @templates = []
          @window_open = true
          @instagram_comments = []
          fake.reset! if faking?
        end

        # Each message the fake created, oldest first. A replay of an
        # idempotency key creates none, as it would not on Vatio.
        def messages = faking? ? fake.messages : []
        # The events published while faking, as the API answered them.
        def events = faking? ? fake.events : []
        # The messages scheduled with schedule_message, as first answered.
        def scheduled = faking? ? fake.scheduled : []

        # Every request, reads included: [method, path, body].
        def requests = faking? ? fake.requests : []

        # What your code posted to the jobs' callback URLs, oldest first.
        def callbacks = faking? ? fake.callbacks : []

        # A job as Vatio would hand one to your async tool's endpoint, to
        # pass to the code under test. Its callbacks land in `callbacks`.
        #
        #   job = Vatio::Server::Testing.job
        #   MatchTherapistsJob.perform_now(job, reason: "anxiety", area: "Ñuñoa")
        #   assert_equal "ok", Vatio::Server::Testing.callbacks.last.body["result"]
        def job(id: "job_test#{rand(1_000_000)}", expires_in: 600)
          Job.new(id: id, callback_url: "#{Server.config.base_url!}#{Job::CALLBACK_PATH}test-#{id}",
            expires_at: Time.now + expires_in)
        end

        # The headers Vatio calls an async tool with, for a request test of
        # its endpoint:
        #
        #   post "/vatio/match", params: { reason: "anxiety" }, headers: Vatio::Server::Testing.job_headers(job)
        def job_headers(job = self.job)
          { Job::HEADER_ID => job.id, Job::HEADER_CALLBACK_URL => job.callback_url,
            Job::HEADER_EXPIRES_AT => job.expires_at&.utc&.iso8601 }.compact
        end

        # The next call answers with this refusal instead -- any call, so
        # `fail_next!(:not_found)` before `message_status` works too.
        def fail_next!(code, status: nil, message: nil, **details)
          code = code.to_s
          fake.fail_next = { code: code, status: status || FAILURES.fetch(code, 422),
                             message: message || "#{code} (Vatio::Server::Testing)", details: details }
        end

        # What `Vatio::Server.templates` answers: Hashes as the API sends
        # them, or Templates.
        def templates = @templates || []

        def window_open? = @window_open != false

        # What `Vatio::Server.instagram_comments` answers, and the comments a
        # `send_message(comment_id:)` can reply to: Hashes as the API sends
        # them (`id`, `text`, `from`, ...).
        def instagram_comments = @instagram_comments || []

        # A webhook request as Vatio would deliver it, for testing your
        # receiver: post `body` with `headers` to its route.
        #
        #   hook = Vatio::Server::Testing.webhook("message.replied", message: { id: 1, external_ref: "x" })
        #   post "/webhooks/vatio", params: hook.body, headers: hook.headers
        #
        # `data` as a Hash, or its keys as keywords, as above.
        def webhook(type, data = {}, secret: Server.config.webhook_secret, id: "evt_#{rand(1_000_000)}", at: Time.now,
                    **fields)
          event = { id: id, type: type, created_at: at.utc.iso8601, workspace: Server.config.workspace,
                    environment: "live", data: data.to_h.merge(fields) }
          body = JSON.generate(event)
          WebhookRequest.new(
            body: body,
            headers: { Webhook::HEADER => Webhook.sign(payload: body, secret: secret, at: at), "Content-Type" => "application/json" },
            event: JSON.parse(body)
          )
        end

        private

        def fake
          Server.instance_variable_get(:@transport)
        end
      end

      # What `webhook` builds: the body to post, its headers, and the event
      # your handler should receive.
      WebhookRequest = Struct.new(:body, :headers, :event, keyword_init: true)

      # The transport the fake installs: the same `call` as the real one,
      # answered from memory.
      class FakeTransport
        attr_accessor :fail_next
        attr_reader :messages, :events, :scheduled, :requests, :callbacks

        def initialize
          @lock = Mutex.new
          reset!
        end

        def reset!
          @lock.synchronize do
            @messages = []
            @events = []
            @scheduled = []
            @payloads = {}
            @by_key = {}
            @requests = []
            @callbacks = []
            @fail_next = nil
            @next_id = 0
          end
        end

        def call(method:, url:, headers: {}, body: nil, **)
          uri = URI.parse(url)
          path = uri.path.sub(%r{\A#{Client::API_PATH}/[^/]+/}o, "")
          query = URI.decode_www_form(uri.query.to_s).to_h
          params = body ? JSON.parse(body) : {}

          @lock.synchronize do
            @requests << [ method.to_s.upcase, path, params ]
            failure = @fail_next
            @fail_next = nil
            return answer_failure(failure) if failure

            route(method.to_s.downcase, path, query, params, headers)
          end
        end

        private

        def route(method, path, query, params, headers)
          return job_callback(path, params) if method == "post" && path.start_with?(Job::CALLBACK_PATH)

          shown = method == "get" && path[%r{\Amessages/(\d+)\z}, 1]
          if method == "post" && path == "messages" && params["at"] then schedule(params, headers["Idempotency-Key"])
          elsif method == "post" && path == "messages" then create(params, headers["Idempotency-Key"])
          elsif method == "post" && path == "events" then publish(params)
          elsif method == "delete" && path.match?(%r{\Amessages(/\d+)?\z}) then cancel(path[%r{\d+}], query["key"])
          elsif method == "delete" && path.match?(%r{\Aevents(/\d+)?\z}) then cancel_event(path[%r{\d+}], query["key"])
          elsif method == "get" && path == "messages" then list(query)
          elsif method == "get" && path == "templates" then json(200, { templates: Testing.templates.map(&:to_h) })
          elsif method == "get" && path == "instagram/comments" then comments(query)
          elsif shown && @payloads[shown.to_i] then json(200, @payloads[shown.to_i])
          elsif shown then refusal(404, "not_found", "Resource not found")
          else refusal(404, "not_found", "No such endpoint in Vatio::Server::Testing: #{method.upcase} #{path}")
          end
        end

        # An event, as the API answers it: scheduled for `at`, or now.
        def publish(params)
          return refusal(422, "event_required", "Send `event`.") if params["event"].to_s.strip.empty?

          user = app_user(params["to"])
          if user
            return refusal(422, "templates_not_supported", "A user of your app takes no template.") if params["template"]
          elsif params["to"].is_a?(Hash) || params["to"].to_s.gsub(/\D/, "").length < 8
            return refusal(422, "invalid_recipient", "to must be a phone number in international format, or { user: }.")
          end

          id = (@next_id += 1)
          event = { "id" => id, "status" => "scheduled", "source" => "api", "channel" => user ? "app" : "whatsapp",
                    "to" => user || "+#{params["to"].to_s.gsub(/\D/, "")}", "user" => user,
                    "event" => params["event"], "at" => params["at"] || Time.now.utc.iso8601, "key" => params["key"],
                    "required" => params["required"] == true, "template" => params["template"],
                    "external_ref" => params["external_ref"], "created_at" => Time.now.utc.iso8601 }
          @events << event.freeze
          json(202, event)
        end

        # A message for later, as the API answers it: `scheduled`, with the id
        # message_status reads. The same key while it waits moves it.
        def schedule(params, key)
          user = app_user(params["to"])
          if user
            return refusal(422, "templates_not_supported", "A user of your app takes no template.") if params["template"]
          elsif params["to"].is_a?(Hash) || params["to"].to_s.gsub(/\D/, "").length < 8
            return refusal(422, "invalid_recipient", "to must be a phone number in international format, or { user: }.")
          end
          if %w[text brief].all? { |field| params[field].to_s.strip.empty? } && params["template"].nil?
            return refusal(422, "content_required", "Send `text`, `brief` or a `template`.")
          end

          if key && @events.any? { |event| event["key"] == key }
            return refusal(409, "key_in_use", "This key already names an event.")
          end

          previous = key && @payloads.values.find { |item| item["idempotency_key"] == key }
          return json(200, previous, "idempotent-replayed" => "true") if previous && previous["status"] != "scheduled"

          id = previous ? previous["id"] : (@next_id += 1)
          message = { "id" => id, "status" => "scheduled", "mode" => nil, "channel" => user ? "app" : "whatsapp",
                      "environment" => "live", "to" => user || "+#{params["to"].to_s.gsub(/\D/, "")}", "user" => user,
                      "chat_id" => nil, "external_ref" => params["external_ref"], "idempotency_key" => key,
                      "brief" => params["brief"], "text" => params["text"], "template" => params["template"],
                      "content" => nil, "preview" => nil, "delivery" => nil, "error" => nil, "at" => params["at"],
                      "sent_at" => nil, "replied_at" => nil, "created_at" => Time.now.utc.iso8601 }
          @payloads[id] = message
          @scheduled << message.freeze unless previous
          json(202, message)
        end

        def cancel(id, key)
          message = id ? @payloads[id.to_i] : @payloads.values.find { |item| item["idempotency_key"] == key }
          return refusal(404, "not_found", "Resource not found") unless message
          unless message["status"] == "scheduled"
            return refusal(409, "message_not_scheduled", "This message is #{message["status"]}, so there is nothing to cancel.")
          end

          @payloads[message["id"]] = message.merge("status" => "cancelled")
          json(200, @payloads[message["id"]])
        end

        def cancel_event(id, key)
          event = @events.find { |item| id ? item["id"] == id.to_i : item["key"] == key }
          return refusal(404, "not_found", "Resource not found") unless event
          unless event["status"] == "scheduled"
            return refusal(409, "event_not_scheduled", "This event is #{event["status"]}, so there is nothing to cancel.")
          end

          cancelled = event.merge("status" => "cancelled").freeze
          @events[@events.index(event)] = cancelled
          json(200, cancelled)
        end

        def create(params, key)
          if key && @payloads.values.any? { |item| item["status"] == "scheduled" && item["idempotency_key"] == key }
            return refusal(409, "key_in_use", "A message scheduled with this key has not gone out yet.")
          end
          if key && (previous = @by_key[key])
            return json(200, @payloads[previous[:id]], "idempotent-replayed" => "true") if previous[:params] == params

            return refusal(409, "idempotency_conflict",
              "Idempotency-Key #{key.inspect} was already used for a different message (#{previous[:id]}).",
              message_id: previous[:id])
          end

          user = app_user(params["to"])
          return refusal(422, "invalid_recipient", "to must be a phone number or { user: }.") if params["to"].is_a?(Hash) && !user

          to = user || params["to"].to_s
          comment = nil
          if params["comment_id"]
            comment = Testing.instagram_comments.map { |item| item.transform_keys(&:to_s) }
              .find { |item| item["id"].to_s == params["comment_id"].to_s }
            return refusal(404, "comment_not_found", "No comment #{params["comment_id"]}.") unless comment
            if @messages.any? { |message| message.comment_id == params["comment_id"].to_s }
              return refusal(409, "comment_already_replied", "Comment #{params["comment_id"]} already has its private reply.")
            end

            to = "@#{comment.dig("from", "username") || comment.dig("from", "id")}"
          end
          instagram = params["channel"].to_s == "instagram" || !comment.nil?
          if user
            return refusal(422, "templates_not_supported", "A user of your app takes no template.") if params["template"]
          elsif comment
            return refusal(422, "templates_not_supported", "Instagram has no message templates.") if params["template"]
          elsif instagram
            return refusal(422, "invalid_recipient", "to must be an Instagram @username or id.") unless to.match?(/\A@?[A-Za-z0-9._]{1,32}\z/)
            return refusal(422, "templates_not_supported", "Instagram has no message templates.") if params["template"]
          elsif to.gsub(/\D/, "").length < 8
            return refusal(422, "invalid_recipient", "to must be a phone number in international format.")
          end
          if params["text"].to_s.strip.empty? && params["brief"].to_s.strip.empty? && params["template"].nil?
            return refusal(422, "content_required", "Send `text`, `brief` or a `template`.")
          end

          open = user || comment || Testing.window_open?
          mode = if open && params["text"] then "text"
          elsif open && params["brief"] then "agent"
          elsif params["template"] && !comment then "template"
          end
          unless mode
            return refusal(422, "outside_window", "The contact has not written in the last 24 hours.",
              last_inbound_at: nil)
          end

          claims = claims_of(params["identity"])
          template = params["template"]&.slice("name", "language", "params")
          text = (params["text"] if mode == "text")
          template = (template if mode == "template")

          id = (@next_id += 1)
          channel = if user then "app"
          elsif instagram then "instagram"
          else "whatsapp"
          end
          payload = {
            id: id, status: "queued", mode: mode, channel: channel, environment: "live",
            to: (user || instagram) ? to : "+#{to.gsub(/\D/, "")}", user: user, comment_id: comment && comment["id"].to_s, chat_id: id,
            external_ref: params["external_ref"], idempotency_key: key,
            brief: params["brief"], text: text, template: template, content: nil, preview: nil, chat_message_id: nil,
            delivery: nil, error: nil, sent_at: nil, replied_at: nil, created_at: Time.now.utc.iso8601
          }
          @payloads[id] = JSON.parse(JSON.generate(payload))
          @by_key[key] = { id: id, params: params } if key
          @messages << Recorded.new(
            id: id, to: params["to"], text: params["text"], brief: params["brief"], template: params["template"],
            external_ref: params["external_ref"], idempotency_key: key, identity: params["identity"],
            subject: claims["sub"], claims: claims.reject { |name, _| Identity::REGISTERED_CLAIMS.include?(name) },
            mode: mode, channel: channel, comment_id: comment && comment["id"].to_s
          ).freeze
          json(202, payload)
        end

        # The `sub` of `to: { user: }`, or nil for a phone or an account.
        def app_user(to)
          return unless to.is_a?(Hash) && to.keys == [ "user" ]

          sub = to["user"].to_s.strip
          sub.empty? ? nil : sub
        end

        # As the callback endpoint answers: progress 202 while the job runs,
        # the result 200 once, the same result again 200 with `duplicate`,
        # anything after a different end 409.
        def job_callback(path, params)
          job_id = path.delete_prefix(Job::CALLBACK_PATH)[/\Atest-(.+)\z/, 1]
          finished = @callbacks.find { |callback| callback.job_id == job_id && callback.result? }
          progress = params.key?("progress") && !params.key?("result")

          if finished
            if progress || finished.body != params
              return refusal(409, "job_closed", "Job #{job_id} already ended.", status: finished_status(finished.body))
            end

            return json(200, { job_id: job_id, status: finished_status(params), duplicate: true })
          end

          @callbacks << Callback.new(job_id: job_id, kind: progress ? :progress : :result, body: params).freeze
          return json(202, { job_id: job_id, status: "pending" }) if progress

          json(200, { job_id: job_id, status: finished_status(params) })
        end

        def finished_status(body) = body["result"] == "error" ? "failed" : "completed"

        def comments(query)
          items = Testing.instagram_comments.map { |item| JSON.parse(JSON.generate(item)) }
          if query["replyable"] == "true"
            replied = @messages.filter_map(&:comment_id)
            items = items.reject { |item| replied.include?(item["id"].to_s) }
          end
          json(200, { comments: items.first((query["limit"] || 50).to_i.clamp(1, 50)), next_before: nil })
        end

        def list(query)
          items = @payloads.values.reverse
          items = items.select { |item| item["external_ref"] == query["external_ref"] } if query["external_ref"]
          items = items.select { |item| item["status"] == query["status"] } if query["status"]
          items = items.select { |item| item["id"] < query["before"].to_i } if query["before"]
          limit = (query["limit"] || 50).to_i.clamp(1, 50)
          page = items.first(limit)
          json(200, { messages: page, next_before: (page.last["id"] if page.size == limit && !page.empty?) })
        end

        def answer_failure(failure)
          if NETWORK_FAILURES.include?(failure[:code])
            raise Unavailable.new("vatio server: #{failure[:message]}", code: failure[:code])
          end

          refusal(failure[:status], failure[:code], failure[:message], **failure[:details])
        end

        def claims_of(token)
          return {} if token.to_s.empty?

          JWT.decode(token, nil, false).first
        rescue JWT::DecodeError
          {}
        end

        def refusal(status, code, message, **details)
          json(status, { error: { code: code, message: message, **details }, request_id: "req_test" },
            "x-request-id" => "req_test")
        end

        def json(status, body, headers = {})
          Response.new(status: status, headers: { "content-type" => "application/json" }.merge(headers),
            body: JSON.generate(body))
        end
      end
    end
  end
end

if defined?(RSpec::Matchers)
  # expect { Order.ship!(order) }.to have_sent_message(to: "+56912345678", external_ref: "order-1042-shipped")
  # expect(Vatio::Server::Testing).to have_sent_message(to: "+56912345678")
  #
  # Every attribute but `to` is compared as given, RSpec matchers included
  # (`text: a_string_including("1042")`); `to` is compared by its digits,
  # so "+56 9 1234 5678" matches "+56912345678".
  RSpec::Matchers.define :have_sent_message do |to: nil, **expected|
    supports_block_expectations

    match do |actual|
      before = Vatio::Server::Testing.messages.size
      actual.call if actual.is_a?(Proc)
      candidates = actual.is_a?(Proc) ? Vatio::Server::Testing.messages.drop(before) : Vatio::Server::Testing.messages

      @found = candidates.select do |message|
        (to.nil? || message.to.to_s.gsub(/\D/, "") == to.to_s.gsub(/\D/, "")) &&
          expected.all? { |name, value| values_match?(value, message.public_send(name)) }
      end
      @candidates = candidates
      !@found.empty?
    end

    failure_message do
      wanted = { to: to, **expected }.compact
      sent = @candidates.map { |message| message.to_h.slice(:to, *expected.keys) }
      "expected a message matching #{wanted.inspect}, but #{sent.empty? ? "none was sent" : "sent: #{sent.inspect}"}"
    end

    failure_message_when_negated do
      "expected no message matching #{{ to: to, **expected }.compact.inspect}, but #{@found.size} were sent"
    end
  end
end
