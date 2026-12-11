# frozen_string_literal: true

require "cgi/escape"

# Rack middleware acting as a fake OIDC authorization server.
# Intercepts GET /fake_oidc/authorize, captures the nonce for later use,
# and redirects to the callback URL with configurable response modes.
class FakeOidcApp
  attr_accessor :last_nonce, :callback_mode, :last_code_challenge, :last_code_challenge_method

  def initialize(main_app)
    @main_app = main_app
    @last_nonce = nil
    @callback_mode = :success
    @last_code_challenge = nil
    @last_code_challenge_method = nil
  end

  def call(env)
    req = Rack::Request.new(env)
    return authorize(req) if req.path_info == "/fake_oidc/authorize"
    @main_app.call(env)
  end

  private

  def authorize(req)
    @last_nonce = req.params["nonce"]
    @last_code_challenge = req.params["code_challenge"]
    @last_code_challenge_method = req.params["code_challenge_method"]
    state = CGI.escape(req.params["state"].to_s)
    redirect_uri = req.params["redirect_uri"]
    sep = redirect_uri.include?("?") ? "&" : "?"

    location = case @callback_mode
    when :error
      "error=access_denied"
    when :error_with_uri
      "error=access_denied&error_description=User+denied&error_uri=#{CGI.escape("http://help.example.com")}"
    when :error_reason
      "error_reason=server_error&error_description=Internal+error"
    when :no_code
      "state=#{state}"
    when :wrong_state
      "code=testcode&state=wrongstate"
    else
      "code=testcode&state=#{state}"
    end

    [302, {"Location" => "#{redirect_uri}#{sep}#{location}", "Content-Type" => "text/html"}, []]
  end

  APP = new(RACK_TEST_APP)
end
