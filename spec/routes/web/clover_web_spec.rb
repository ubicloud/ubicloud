# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover do
  it "handles CSRF token errors" do
    visit "/login"
    find("#login-form input[name=_csrf]", visible: :all).set("")
    click_button "Sign in"

    expect(page.status_code).to eq(400)
    expect(page.title).to eq "Ubicloud - Invalid Security Token"
    expect(page).to have_content("An invalid security token was submitted, please click back, refresh, and try again.")
  end

  it "does not redirect to requested path if path is too long" do
    create_account
    visit("/a" * 2048)
    expect(page.status_code).to eq(200)
    expect(page).to have_current_path("/login", ignore_query: true)
    fill_in "Email Address", with: TEST_USER_EMAIL
    click_button "Sign in"
    fill_in "Password", with: TEST_USER_PASSWORD
    click_button "Sign in"
    expect(page.title).to end_with("Dashboard")
  end

  if Config.unfrozen_test?
    if ENV["FORCE_AUTOLOAD"] == "1"
      it "raises for access to hidden models" do
        visit "/webhook/hidden-model-access"
        expect(page.body).to eq "Attempt to access a hidden model in Clover"
      end

      it "raises for access to hidden model method" do
        visit "/webhook/hidden-model-method-call"
        expect(page.body).to eq "Calling Account.inspect directly in Clover is not allowed"
      end
    end

    it "raises error if no_authorization_needed called when not needed or already authorized" do
      create_account.create_project_with_default_policy("project-1")
      login

      visit "/test-no-authorization-needed/once"
      expect(page.status_code).to eq(200)

      visit "/test-no-authorization-needed/authorization-error"
      expect(page.status_code).to eq(403)

      multiple_re = /called no_authorization_needed when authorization already not needed: /
      missing_re = /no authorization check for /
      expect { visit "/test-no-authorization-needed/twice" }.to raise_error(RuntimeError, multiple_re)
      expect { visit "/test-no-authorization-needed/after-authorization" }.to raise_error(RuntimeError, multiple_re)
      expect { visit "/test-no-authorization-needed/never" }.to raise_error(RuntimeError, missing_re)
      expect { visit "/test-no-authorization-needed/runtime-error" }.to raise_error(RuntimeError, missing_re)
    end

    it "raises original exception and not no authorization check exception when using SHOW_ERRORS" do
      show_errors = ENV["SHOW_ERRORS"]
      ENV["SHOW_ERRORS"] = "1"
      create_account.create_project_with_default_policy("project-1")
      login
      expect { visit "/test-no-authorization-needed/runtime-error" }.to raise_error(RuntimeError, "foo")
    ensure
      ENV.delete("SHOW_ERRORS") unless show_errors
    end

    describe "check_object_exists" do
      before do
        create_account
        login
      end

      it "returns the result of the block if the object exists" do
        visit "/test-check-object-exists"
        expect(page.status_code).to eq(200)
        expect(page.body).to eq "destroyed"
        expect(Project.where(name: "t").count).to eq 0
      end

      it "treats the object as not found if it was concurrently deleted" do
        visit "/test-check-object-exists?concurrently_deleted=1"
        expect(page.status_code).to eq(404)
        expect(Project.where(name: "t").count).to eq 0
      end
    end

    it "raises error for non-GET request without audit logging" do
      expect { post "/webhook/test-no-audit-logging/test" }.to raise_error(RuntimeError, /no audit logging for /)
    end
  end

  it "raises error for unsupported audit log action" do
    create_account.create_project_with_default_policy("project-1")
    expect { post "/webhook/test-no-audit-logging/bad" }.to raise_error(RuntimeError, "unsupported audit_log action: bad_action")
  end

  it "handles typecast errors when rendering validation failure template errors" do
    visit "/webhook/test-typecast-error-during-validation-failure"

    expect(page.title).to eq("Ubicloud - Invalid Parameter Type")
    expect(page.status_code).to eq(400)
    expect(Page.count).to eq 0
  end

  it "returns 400 without paging for malformed query strings" do
    post "/login", {}, {"QUERY_STRING" => "x=%zz", "HTTP_ACCEPT" => "application/json"}

    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body).dig("error", "type")).to eq("BadRequest")
    expect(Page.count).to eq 0
  end

  it "handles missing handle_validation_failure_call" do
    expect(Clog).to receive(:emit).with("web error without handle_validation_failure", instance_of(Hash)).and_call_original
    expect { visit "/webhook/test-missing-handle-validation-failure" }.to raise_error(RuntimeError, /Request failure without handle_validation_failure/)
  end

  it "handles missing handle_validation_failure_call when using production default of showing error template" do
    ENV["SHOW_WEB_ERROR_PAGE"] = "1"
    expect(Clog).to receive(:emit).with("web error without handle_validation_failure", instance_of(Hash)).and_call_original
    visit "/webhook/test-missing-handle-validation-failure"
    expect(page.title).to eq "Ubicloud - InvalidRequest"
    expect(page).to have_content "expected string but received {}"
  ensure
    ENV.delete("SHOW_WEB_ERROR_PAGE")
  end

  it "handles expected errors" do
    expect(Clog).to receive(:emit).with("route exception", instance_of(Hash)).and_call_original

    visit "/webhook/test-error"

    expect(page.title).to eq("Ubicloud - UnexpectedError")
  end

  it "raises unexpected errors in test environment" do
    expect(Clog).not_to receive(:emit)

    expect { visit "/webhook/test-error?message=treat+as+unexpected+error" }.to raise_error(RuntimeError, "treat as unexpected error")
  end

  it "pages for unexpected errors and deduplicates repeats" do
    visit "/webhook/test-error"
    expect(page.title).to eq("Ubicloud - UnexpectedError")

    pg = Page.active.first!(tag: "Clover500-RuntimeError")
    expect(pg.severity).to eq("warning")
    expect(pg.details["exception"]["class"]).to eq("RuntimeError")
    expect(pg.details["exception"]["message"]).to eq("test error")
    expect(pg.details["request_method"]).to eq("GET")
    expect(pg.details["request_path"]).to eq("/webhook/test-error")
    expect(pg.resource_id).to be_nil
    expect(pg.details["exception"]["backtrace"]).to be_a(Array)
    expect(pg.details["exception"]["backtrace"].first).to include("clover.rb")

    visit "/webhook/test-error"
    expect(Page.active.where(tag: "Clover500-RuntimeError").count).to eq 1
  end

  it "still serves the error response when paging fails" do
    expect(Prog::PageNexus).to receive(:assemble).with(
      "Unexpected RuntimeError in Clover web request",
      ["Clover500", "RuntimeError"],
      [],
      resource_id: nil,
      severity: "warning",
      extra_data: {
        request_method: "GET",
        request_path: "/webhook/test-error",
        exception: {
          message: "test error",
          class: "RuntimeError",
          backtrace: instance_of(Array),
        },
      },
    ).and_raise(RuntimeError.new("paging failure"))
    allow(Clog).to receive(:emit).and_call_original
    expect(Clog).to receive(:emit).with("failed to page for unexpected error", instance_of(Hash)).and_call_original

    visit "/webhook/test-error"

    expect(page.title).to eq("Ubicloud - UnexpectedError")
    expect(Page.count).to eq 0
  end

  it "pages for unexpected errors on the runtime host" do
    expect(Vm).to receive(:from_runtime_jwt_payload).and_raise(RuntimeError.new("test error"))

    get "/runtime/test", {}, {"HTTP_ACCEPT" => "application/json"}

    expect(last_response.status).to eq(500)
    expect(JSON.parse(last_response.body)["type"]).to eq("UnexpectedError")
    expect(Page.count).to eq 1
  end

  if ENV["PROCESS_TYPE"] == "web"
    it "disallows SSH access from web process" do
      visit "/webhook/test-ssh-access"
      expect(page.body).to eq "undefined-undefined method 'start' for module Net::SSH-Sshable#cmd is not allowed from the web process"
    end
  end

  it "does not have broken links" do
    create_account
    login

    visited = {"" => true}
    failures = []
    queue = Queue.new
    queue.push([nil, "/"])

    pop = lambda do
      queue.pop(true)
    rescue ThreadError
    end

    while (tuple = pop.call)
      from, path = tuple

      next if visited[path]

      visited[path] = true
      visit path

      if page.status_code == 404
        failures << [from, path]
      end

      if page.response_headers["content-type"].include?("text/html")
        links = page.all("a").map do |a|
          a["href"].sub(/#.*\z/, "")
        end

        links.reject! do |path|
          path.empty? || path.start_with?(%r{https://|mailto:})
        end

        links.each do |path|
          queue.push [page.current_path, path]
        end
      end
    end

    expect(failures).to be_empty
  end
end
