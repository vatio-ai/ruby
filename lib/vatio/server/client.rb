# frozen_string_literal: true

require "uri"

module Vatio
  module Server
    # The server API, one method per endpoint. `Vatio::Server.send_message`
    # and friends use one built from `Vatio::Server.config`; build your own
    # for a second key:
    #
    #   staging = Vatio::Server::Client.new(server_key: ENV["VATIO_PREVIEW_KEY"], workspace: "acme")
    class Client
      API_PATH = "/api/server/v1"

      attr_reader :config

      def initialize(config = nil, transport: nil, **options)
        @config = config || Config.new(**options)
        @transport = transport
      end

      # Writes to `to` first. Returns a Message, `queued`: it is recorded
      # and on its way, and the send itself happens a moment later -- read it
      # back with `message_status` or hear about it on your webhook. For later,
      # schedule_message.
      #
      # to:       a phone number, or on Instagram the person's @username or
      #           Instagram-scoped id, or `{ user: "42" }`: a signed-in user
      #           of your app, by the `sub` of the tokens your app signs for
      #           them. In the app it is written into their conversation,
      #           with no window and no template, up to 3 a day per person;
      #           your webhook hears `message.sent` to send the push.
      # channel:  "whatsapp" (the default), "instagram", or "app" (implied by
      #           `to: { user: }`). An Instagram DM only reaches someone who
      #           wrote in the last 24 hours, and takes no template.
      # comment_id: an Instagram comment on your posts (an `instagram.comment`
      #           webhook, or `instagram_comments`): a private reply, the one
      #           DM Instagram lets you send whoever wrote it, within 7 days.
      #           Needs no `to` or `channel`.
      # text:     your own words, sent as is.
      # brief:    what to tell them, for the agent to write the message from,
      #           in their language and with its tools. Inside the 24-hour
      #           window the agent writes it; outside it the template goes,
      #           and the agent has the brief when they answer.
      # template: { name:, language:, params: [], buttons: [{ index:, params: [] }] },
      #           used only when the 24-hour window is closed -- send it too
      #           to always reach the person. `buttons` fills URL buttons
      #           whose link ends in {{1}}. Or { name:, language:, components: [] }
      #           with Meta's own send components, for anything else a
      #           template takes (a header, named parameters, a coupon code).
      #           An authentication template takes `code:` instead of params,
      #           with no text, and is sent whatever the window.
      #
      # idempotency_key defaults to external_ref. Same key, same request:
      # Vatio answers with the message the first one made and sends nothing
      # (`replayed?`). Same key, different request: Conflict. So give each
      # message its own ref -- "order-1042-shipped", not "order-1042".
      #
      # subject: signs an identity for that user (aud: the workspace, exp:
      # now + identity_ttl), so a private tool can run when they answer. The
      # exp has to cover how long they may take to: past it, they are
      # answered as a stranger. Or pass a token you signed as `identity:`.
      def send_message(to: nil, channel: nil, comment_id: nil, text: nil, brief: nil, template: nil, external_ref: nil,
                       idempotency_key: nil, subject: nil, claims: {}, identity_ttl: IDENTITY_TTL, identity: nil)
        raise ArgumentError, "vatio server: pass subject: or identity:, not both" if subject && identity

        identity ||= identity_for(subject: subject, claims: claims, ttl: identity_ttl) if subject
        key = present(idempotency_key) || present(external_ref)
        body = {
          to: recipient(to),
          channel: channel&.to_s,
          comment_id: comment_id&.to_s,
          text: text,
          brief: brief,
          template: template && normalize_template(template),
          external_ref: external_ref,
          identity: identity
        }.compact

        response = request(:post, "messages", body: body, headers: key ? { "Idempotency-Key" => key } : {})
        Message.from(response.body, replayed: response.headers["idempotent-replayed"] == "true")
      end

      # The same message, sent at `at` (a Time, or ISO 8601 with its offset)
      # rather than now, on WhatsApp or in your app. It waits on Vatio, and
      # when it is due goes out as send_message would then: the window, the
      # template and quiet hours are checked at that time. Returns a Message,
      # `scheduled?`, with the id it keeps once it goes out: message_status
      # reads it, cancel_message calls it off. `key` (external_ref when left
      # out) names it: scheduled again with the same key while it waits, it
      # is moved or rewritten; once it went out, that message is answered.
      def schedule_message(to:, at:, channel: nil, text: nil, brief: nil, template: nil, key: nil, external_ref: nil,
                           subject: nil, claims: {}, identity_ttl: IDENTITY_TTL, identity: nil)
        raise ArgumentError, "vatio server: pass subject: or identity:, not both" if subject && identity

        identity ||= event_identity(subject, claims, identity_ttl, at) if subject
        key = present(key) || present(external_ref)
        body = {
          to: recipient(to), channel: channel&.to_s, at: at.respond_to?(:iso8601) ? at.iso8601 : at, text: text,
          brief: brief, template: template && normalize_template(template), external_ref: external_ref,
          identity: identity
        }.compact
        response = request(:post, "messages", body: body, headers: key ? { "Idempotency-Key" => key } : {})
        Message.from(response.body, replayed: response.headers["idempotent-replayed"] == "true")
      end

      # Calls off a scheduled message that has not gone out, by its id or
      # its key. Returns the Message, `cancelled?`.
      def cancel_message(id = nil, key: nil)
        raise ArgumentError, "vatio server: pass the id or key:" if id.nil? && present(key).nil?

        response = id ? request(:delete, "messages/#{escape(id)}") : request(:delete, "messages", query: { key: key })
        Message.from(response.body)
      end

      # Calls off an event still waiting, by its id or its key. Returns it as
      # the API shows it, `cancelled`.
      def cancel_event(id = nil, key: nil)
        raise ArgumentError, "vatio server: pass the id or key:" if id.nil? && present(key).nil?

        id ? request(:delete, "events/#{escape(id)}").body : request(:delete, "events", query: { key: key }).body
      end

      # Wakes the agent for one person: `event` is what happened, or what to
      # tell them; at `at` (now when left out) the agent looks things up and
      # writes, or nothing when there is nothing to say -- with `required`
      # it always writes. `key` names it, so publishing it again moves or
      # rewrites it while it waits. Returns the event as the API shows it.
      #
      # to: a phone number (WhatsApp), or `{ user: "42" }` for a signed-in
      # user of your app: the agent writes in their conversation in the app
      # and your webhook hears `message.sent` (with `chat_id` and `preview`)
      # to send the push. No `template` for a user of the app.
      #
      # subject / identity: as in send_message, so a private tool runs in the
      # turn that writes. For an event `at` a later time, a token this signs
      # is good only from then (`nbf`) until identity_ttl after it, rather
      # than from now: it waits on the event and then sits on the chat.
      def publish_event(to:, event:, at: nil, key: nil, required: false, template: nil, external_ref: nil,
                        subject: nil, claims: {}, identity_ttl: IDENTITY_TTL, identity: nil)
        raise ArgumentError, "vatio server: pass subject: or identity:, not both" if subject && identity

        identity ||= event_identity(subject, claims, identity_ttl, at) if subject
        body = {
          to: recipient(to), event: event, at: at.respond_to?(:iso8601) ? at.iso8601 : at, key: key, required: required || nil,
          template: template && normalize_template(template), external_ref: external_ref, identity: identity
        }.compact
        request(:post, "events", body: body).body
      end

      def message_status(id)
        Message.from(request(:get, "messages/#{escape(id)}").body)
      end

      # Newest first, up to 50 a page. `status` is scheduled, queued, sent,
      # failed, skipped or cancelled; `external_ref` finds the messages for one
      # of your own records.
      def messages(external_ref: nil, status: nil, limit: nil, before: nil)
        query = { external_ref: external_ref, status: status, limit: limit, before: before }.compact
        MessageList.from(request(:get, "messages", query: query).body)
      end

      # Comments on your Instagram posts, newest first, up to 50 a page.
      # `replyable: true` keeps the ones still waiting for a private reply.
      def instagram_comments(replyable: nil, media_id: nil, limit: nil, before: nil)
        query = { replyable: replyable, media_id: media_id, limit: limit, before: before }.compact
        InstagramCommentList.from(request(:get, "instagram/comments", query: query).body)
      end

      def templates
        Array(request(:get, "templates").body["templates"]).map { |item| Template.from(item) }
      end

      # The identity token a message carries, signed with this client's
      # `identity` config (Vatio::Identity's unless given) for its workspace.
      # Sign once and pass it as `identity:` if you retry a call yourself: a
      # token signed again is a different request to the idempotency check,
      # and answers Conflict.
      def identity_for(subject:, claims: {}, ttl: IDENTITY_TTL)
        Identity.token_for(subject: subject, claims: claims, expires_in: ttl.to_i,
                           audience: config.workspace!, config: config.identity)
      end

      private

      def transport
        @transport || Server.transport
      end

      def request(method, path, query: nil, body: nil, headers: {})
        url = "#{config.base_url!}#{API_PATH}/#{escape(config.workspace!)}/#{path}"
        url += "?#{URI.encode_www_form(query)}" if query && !query.empty?

        response = transport.call(
          method: method,
          url: url,
          headers: {
            "Authorization" => "Bearer #{config.server_key!}",
            "Accept" => "application/json",
            "Content-Type" => "application/json",
            "User-Agent" => "vatio-sdk-ruby/#{Identity::VERSION}"
          }.merge(headers),
          body: body && JSON.generate(body),
          open_timeout: config.open_timeout,
          read_timeout: config.read_timeout
        )

        parsed = parse(response.body)
        raise Error.from_response(response.status, parsed, response.headers) unless (200..299).cover?(response.status)

        unless parsed.is_a?(Hash)
          raise Unavailable.new("vatio server: HTTP #{response.status} with a body that is not JSON",
            code: "invalid_response", status: response.status, request_id: response.headers["x-request-id"])
        end

        Response.new(status: response.status, headers: response.headers, body: parsed)
      end

      def parse(body)
        return nil if body.nil? || body.empty?

        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      # Accepts a Hash with symbol or string keys, or anything with `to_h`.
      def normalize_template(template)
        hash = template.to_h.transform_keys(&:to_s)
        if hash.key?("components")
          return { name: hash["name"], language: hash["language"], components: Array(hash["components"]) }
        end

        { name: hash["name"], language: hash["language"], params: Array(hash["params"]).map(&:to_s),
          code: hash["code"]&.to_s, buttons: normalize_buttons(hash["buttons"]) }.compact
      end

      # [{ index: 0, params: ["ABC123"] }]: the value of each URL button whose
      # link ends in {{1}}, by its position.
      def normalize_buttons(buttons)
        return nil if buttons.nil? || buttons.empty?

        buttons.map do |button|
          button = button.to_h.transform_keys(&:to_s)
          { index: button["index"], params: Array(button["params"]).map(&:to_s) }
        end
      end

      # A phone number or an account as a string; a user of the app as
      # { user: "<sub>" }.
      def recipient(to)
        return nil if to.nil?
        return to.to_s unless to.is_a?(Hash)

        hash = to.transform_keys(&:to_s)
        raise ArgumentError, "vatio server: to is a phone number or { user: \"<sub>\" }" unless hash.keys == [ "user" ]

        { user: hash["user"].to_s }
      end

      # Now to now + ttl for an event due now; `nbf` = at to at + ttl for one
      # due later, so the token is never good while it only waits.
      def event_identity(subject, claims, ttl, at)
        due = due_time(at)
        ahead = due ? (due - Time.now).ceil : 0
        return identity_for(subject: subject, claims: claims, ttl: ttl) if ahead <= 0

        identity_for(subject: subject, claims: claims.merge("nbf" => due.to_i), ttl: ttl.to_i + ahead)
      end

      # `at` as a Time: a Time, a DateTime, or an ISO 8601 string; nil for none.
      def due_time(at)
        time = at.is_a?(String) ? Time.iso8601(at) : at
        time.respond_to?(:to_time) ? time.to_time : nil
      rescue ArgumentError
        nil
      end

      def present(value)
        value = value.to_s.strip
        value.empty? ? nil : value
      end

      def escape(value) = URI.encode_www_form_component(value.to_s)
    end
  end
end
