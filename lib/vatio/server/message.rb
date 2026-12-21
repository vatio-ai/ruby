# frozen_string_literal: true

module Vatio
  module Server
    # Shared by the values below: the API's JSON, read into a frozen struct.
    # Keys this version does not know are dropped rather than refused, so a
    # field Vatio adds tomorrow does not break today's gem.
    module Value
      module_function

      def time(value)
        value && Time.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end

      def build(klass, hash, **extra)
        hash = (hash || {}).transform_keys(&:to_s)
        attrs = klass.members.to_h { |name| [ name, hash[name.to_s] ] }
        klass.new(**attrs, **extra).freeze
      end
    end

    # A message your backend sent, as Vatio reports it -- the same shape on
    # the response, on `message_status`, and in every webhook's
    # `data["message"]`:
    #
    #   Vatio::Server::Message.from(event["data"]["message"])
    #
    # `status` is the message's own state: scheduled (waiting for `at`),
    # queued (recorded, not sent yet), sent, failed (with `error["code"]`),
    # skipped, or cancelled (a scheduled one called off). `content` is what reached the
    # phone -- the agent's words, your text as sent, or the template rendered
    # -- and `chat_message_id` its row in the conversation, once it is sent.
    # `preview` is its first 140 characters, for a push notification. In the
    # app (`channel` "app"), `user` is the `sub` it went to and `chat_id` the
    # conversation the push opens.
    # `delivery` is Meta's word on it -- sent, delivered, read or failed --
    # once there is one. Nested hashes (`template`, `delivery`, `error`) keep
    # the API's string keys.
    Message = Struct.new(
      :id, :status, :mode, :channel, :environment, :to, :user, :comment_id, :chat_id, :external_ref, :idempotency_key,
      :brief, :text, :template, :content, :preview, :chat_message_id, :delivery, :error, :at, :sent_at, :replied_at,
      :created_at, :replayed,
      keyword_init: true
    ) do
      def self.from(hash, replayed: false)
        hash = (hash || {}).transform_keys(&:to_s)
        times = %w[at sent_at replied_at created_at].to_h { |key| [ key, Value.time(hash[key]) ] }
        Value.build(self, hash.merge(times).except("replayed"), replayed: replayed)
      end

      # True when the request reused an idempotency key: this is the message
      # the first request made, as it stands now, and nothing new was sent.
      def replayed? = replayed == true

      def scheduled? = status == "scheduled"
      def cancelled? = status == "cancelled"
      def queued? = status == "queued"
      def sent? = status == "sent"
      def failed? = status == "failed"
      def replied? = !replied_at.nil?

      def error_code = error && error["code"]

      def app? = channel == "app"
    end

    # A comment on your Instagram posts, which a private reply answers:
    # `send_message(comment_id: comment.id, text: ...)`. `from` is
    # `{"id", "username"}`, `media` `{"id", "product_type"}`. `reply_until` is
    # when Instagram stops taking the reply; `replied_message_id` the message
    # that took it, once one did.
    InstagramComment = Struct.new(
      :id, :text, :from, :media, :parent_id, :live, :created_at, :reply_until, :replied_message_id,
      keyword_init: true
    ) do
      def self.from(hash)
        hash = (hash || {}).transform_keys(&:to_s)
        times = %w[created_at reply_until].to_h { |key| [ key, Value.time(hash[key]) ] }
        Value.build(self, hash.merge(times))
      end

      def username = from && from["username"]
      def replied? = !replied_message_id.nil?
      def replyable?(now: Time.now) = !replied? && !reply_until.nil? && now < reply_until
    end

    InstagramCommentList = Struct.new(:comments, :next_before, keyword_init: true) do
      include Enumerable

      def self.from(hash)
        hash = (hash || {}).transform_keys(&:to_s)
        new(comments: Array(hash["comments"]).map { |item| InstagramComment.from(item) }.freeze,
            next_before: hash["next_before"]).freeze
      end

      def each(&) = comments.each(&)
    end

    # One page of `messages`, newest first. Pass `next_before` back as
    # `before:` for the next one; it is nil on the last page.
    MessageList = Struct.new(:messages, :next_before, keyword_init: true) do
      include Enumerable

      def self.from(hash)
        hash = (hash || {}).transform_keys(&:to_s)
        new(
          messages: Array(hash["messages"]).map { |item| Message.from(item) }.freeze,
          next_before: hash["next_before"]
        ).freeze
      end

      def each(&block) = messages.each(&block)
      def next_page? = !next_before.nil?

      # The page's messages, not the struct's members, which is what Struct
      # would answer for these ahead of Enumerable.
      def to_a = messages.dup
      alias_method :entries, :to_a
      def size = messages.size
      alias_method :length, :size
    end
  end
end
