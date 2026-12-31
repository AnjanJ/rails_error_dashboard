# frozen_string_literal: true

require "rails_helper"
require "puma"
require "puma/server"
require "socket"

# hardening-1-0-rc2/REQ-149. The answer to an AI question is streamed, from a provider that charges for
# each question. A real server and a real connection to a provider: a request
# spec's client reads the whole body before it returns, and a WebMock stub hands
# over a whole answer, so neither can tell a streamed answer from a held one.
#
# Committed rows (:non_transactional): the server's threads have connections of
# their own.
RSpec.describe "AI Help, streamed by a real server", :non_transactional do
  self.use_transactional_tests = false

  # Sends the first words of an answer, then the rest once the test lets it.
  # Held for longer than PATIENCE, it goes on by itself, and says so.
  class SlowProvider
    PATIENCE = 3

    attr_reader :requests, :gave_up

    def initialize
      @socket = TCPServer.new("127.0.0.1", 0)
      @requests = 0
      @gave_up = false
      @go_on = Queue.new
      @thread = Thread.new { loop { answer(@socket.accept) } }
      @thread.report_on_exception = false
    end

    def url = "http://127.0.0.1:#{@socket.addr[1]}/v1/responses"
    def go_on = @go_on << true

    def stop
      @thread.kill
      @thread.join
      @socket.close
    end

    private

    def answer(client)
      headers = client.gets("\r\n\r\n")
      client.read(headers[/^content-length: (\d+)/i, 1].to_i)
      @requests += 1
      client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
      say(client, "First words")
      @gave_up = true unless @go_on.pop(timeout: PATIENCE)
      say(client, " and the rest")
    ensure
      client.close
    end

    def say(client, text)
      client.write("data: #{{ type: "response.output_text.delta", delta: text }.to_json}\n\n")
    end
  end

  let(:config) { RailsErrorDashboard.configuration }
  let(:provider) { SlowProvider.new }
  let(:server) { Puma::Server.new(Rails.application, nil, min_threads: 1, max_threads: 2, log_writer: Puma::LogWriter.null) }

  before do
    RailsErrorDashboard.reset_configuration!
    config.authenticate_with = -> { true }
    config.llm_provider = :openai
    config.llm_api_key = "test-key"
    config.llm_model = "gpt-5"
    config.llm_openai_endpoint = :responses
    stub_const("RailsErrorDashboard::Services::LlmClient::OPENAI_RESPONSES_URL", provider.url)
    ActionController::Base.allow_forgery_protection = false
    WebMock.disable! # some versions read a real answer to its end before handing it over
  end

  after do
    server.stop(true)
    provider.stop
    WebMock.enable!
    ActionController::Base.allow_forgery_protection = true
    RailsErrorDashboard.reset_configuration!
  end

  it "passes each piece on as it comes, and asks the provider once", :aggregate_failures do
    error = create(:error_log)
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    question = { question: "why?" }.to_json

    client = TCPSocket.new("127.0.0.1", port)
    client.write("POST /error_dashboard/errors/#{error.id}/ai_help HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" \
                 "Content-Type: application/json\r\nContent-Length: #{question.bytesize}\r\n\r\n#{question}")
    head = client.gets("\r\n\r\n")
    beginning = client.gets("First words")
    held = provider.gave_up # the provider had to finish before the client saw anything
    provider.go_on
    rest = client.read
    client.close

    expect(head).to start_with("HTTP/1.1 200").and match(/^content-type: text\/event-stream/i).and match(/^cache-control: no-cache\r$/i)
    expect(beginning).to end_with("First words")
    expect(held).to be(false)
    expect(rest).to include(" and the rest", "event: done")
    expect(provider.requests).to eq(1)
  end
end
