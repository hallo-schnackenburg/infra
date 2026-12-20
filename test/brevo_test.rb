# frozen_string_literal: true

require_relative "test_helper"

class BrevoTest < Minitest::Test
  # Answers (status, body) by "METHOD path"; records the calls.
  class FakeHttp
    attr_reader :calls

    def initialize(answers)
      @answers = answers
      @calls = []
    end

    def call(method, url, headers, body)
      path = url.sub("https://api.brevo.com/v3", "")
      @calls << [method, path, headers["api-key"], body && JSON.parse(body)]
      status, data = @answers.fetch("#{method} #{path}") { [404, { "message" => "Not found" }] }
      [status, JSON.generate(data)]
    end
  end

  DNS = {
    "brevo_code" => { "host_name" => "@", "type" => "TXT", "value" => "brevo-code:abc", "status" => false },
    "dkim1Record" => { "host_name" => "brevo1._domainkey", "type" => "CNAME", "value" => "b1.example.brevo.com", "status" => false },
    "note" => "not a record"
  }.freeze

  def test_from_env_needs_the_key
    assert_nil Infra::Brevo.from_env({})
    assert_kind_of Infra::Brevo, Infra::Brevo.from_env({ "BREVO_INFRA_API_KEY" => "k" })
  end

  def test_a_domain_that_is_not_there_is_nil
    assert_nil Infra::Brevo.new(api_key: "k", http: FakeHttp.new({})).domain("mail.example.org")
  end

  def test_the_dns_records_are_found_whatever_their_keys_are_called
    assert_equal [{ host: "@", type: "TXT", value: "brevo-code:abc" }, { host: "brevo1._domainkey", type: "CNAME", value: "b1.example.brevo.com" }],
                 Infra::Brevo.records("dns_records" => DNS)
    assert_equal [], Infra::Brevo.records({})
  end

  def test_a_domain_is_added_and_authenticated
    http = FakeHttp.new("POST /senders/domains" => [201, { "dns_records" => DNS }], "PUT /senders/domains/mail.example.org/authenticate" => [200, { "message" => "ok" }])
    brevo = Infra::Brevo.new(api_key: "k", http: http)
    assert_equal DNS, brevo.create_domain("mail.example.org")["dns_records"]
    brevo.authenticate("mail.example.org")
    assert_equal ["POST", "/senders/domains", "k", { "name" => "mail.example.org" }], http.calls[0]
    assert_equal %w[PUT /senders/domains/mail.example.org/authenticate], http.calls[1].first(2)
  end

  def test_a_refusal_says_what_and_never_the_key
    http = FakeHttp.new("PUT /senders/domains/x.org/authenticate" => [400, { "message" => "DKIM mismatch" }])
    error = assert_raises(Infra::Brevo::Error) { Infra::Brevo.new(api_key: "secret-key", http: http).authenticate("x.org") }
    assert_includes error.message, "(400) DKIM mismatch"
    refute_includes error.message, "secret-key"
  end

  def test_the_mails_per_day
    http = FakeHttp.new("GET /smtp/statistics/reports?startDate=2026-11-21&endDate=2026-12-20" => [200, { "reports" => [{ "date" => "2026-12-20", "requests" => 3 }] }])
    assert_equal({ "2026-12-20" => { "date" => "2026-12-20", "requests" => 3 } }, Infra::Brevo.new(api_key: "k", http: http).daily_mails("2026-11-21", "2026-12-20"))
  end
end
