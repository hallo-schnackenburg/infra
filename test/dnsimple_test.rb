# frozen_string_literal: true

require_relative "test_helper"

class DNSimpleTest < Minitest::Test
  def client(http) = Infra::DNSimple.new(account_id: "1010", token: "secret", zone: "example.com", http: http)

  def test_from_env_needs_both_values
    assert_nil Infra::DNSimple.from_env("example.com", { "DNSIMPLE_ACCOUNT_ID" => "1" })
    assert_kind_of Infra::DNSimple, Infra::DNSimple.from_env("example.com", { "DNSIMPLE_ACCOUNT_ID" => "1", "DNSIMPLE_API_TOKEN" => "t" })
  end

  def test_a_cname_is_read_by_name_and_type_without_the_trailing_dot
    seen = nil
    http = lambda do |method, url, headers, _body|
      seen = [method, url, headers["Authorization"]]
      [200, JSON.generate(data: [{ "name" => "kalender", "type" => "CNAME", "content" => "x.pages.dev." }])]
    end
    assert_equal "x.pages.dev", client(http).cname("kalender")
    assert_equal ["GET", "https://api.dnsimple.com/v2/1010/zones/example.com/records?name=kalender&type=CNAME", "Bearer secret"], seen
  end

  def test_no_record_is_nil_and_another_name_does_not_count
    http = ->(*) { [200, JSON.generate(data: [{ "name" => "other", "type" => "CNAME", "content" => "y" }])] }
    assert_nil client(http).cname("kalender")
  end

  def test_create_posts_the_record
    seen = nil
    http = ->(method, url, _h, body) { seen = [method, url, body]; [201, JSON.generate(data: {})] }
    client(http).create_cname("fotos", "p.pages.dev")
    assert_equal ["POST", "https://api.dnsimple.com/v2/1010/zones/example.com/records", %({"name":"fotos","type":"CNAME","content":"p.pages.dev","ttl":3600})], seen
  end

  def test_a_refused_record_says_why
    http = ->(*) { [400, JSON.generate(message: "Validation failed", errors: { "name" => ["Record name conflicts with another record"] })] }
    error = assert_raises(Infra::DNSimple::Error) { client(http).create_cname("id", "x.pages.dev") }
    assert_includes error.message, "(400) Validation failed"
    assert_includes error.message, "name: Record name conflicts with another record"
    assert_includes error.message, %(sent {"name":"id","type":"CNAME","content":"x.pages.dev","ttl":3600})
    refute_includes error.message, "secret"
  end

  def test_an_error_names_the_status_and_never_the_token
    http = ->(*) { [401, JSON.generate(message: "Authentication failed")] }
    error = assert_raises(Infra::DNSimple::Error) { client(http).cname("x") }
    assert_match(/401.*Authentication failed/, error.message)
    refute_includes error.message, "secret"
  end
end
