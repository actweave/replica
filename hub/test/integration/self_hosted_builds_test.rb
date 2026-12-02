require "test_helper"

class SelfHostedBuildsTest < ActionDispatch::IntegrationTest
  setup do
    @previous_runner = ENV["REPLICA_BUILD_RUNNER"]
    ENV["REPLICA_BUILD_RUNNER"] = "self_hosted"
    @configuration = github_app_configurations.create_installed
  end

  teardown do
    ENV["REPLICA_BUILD_RUNNER"] = @previous_runner
  end

  test "authenticated pushes and authorized refresh request repository discovery without workflow setup" do
    payload = repository_payload(2001, "example/prototype")
    stub_github_sign_in(repositories: [ payload ], permissions: { 2001 => "push" })
    sign_in_to_hub
    repository = Repository.find_by!(github_id: 2001)
    get repository_path(repository.route_id), headers: { "Accept" => "application/json" }
    assert_response :success
    assert_nil response.parsed_body.fetch("data")["workflowInstallation"]
    assert_not_requested :get, %r{/contents/\.github/workflows/replica\.yml}

    assert_enqueued_with(job: GithubAppConfiguration::DiscoverBuildsJob, args: [ @configuration, repository ]) do
      post poll_repository_path(repository.route_id)
    end
    assert_response :accepted
    body = JSON.generate(installation: { id: 456 }, repository: { id: 2001 }, ref: "refs/heads/main", deleted: false)
    assert_enqueued_with(job: GithubAppConfiguration::DiscoverBuildsJob, args: [ @configuration, repository ]) do
      post github_webhooks_path, params: body, headers: {
        "Content-Type" => "application/json", "X-GitHub-Event" => "push", "X-GitHub-Delivery" => "push-1",
        "X-Hub-Signature-256" => "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", @configuration.webhook_secret, body)}"
      }
    end
    assert_response :accepted
  end
  test "writers build synchronized branches once and retain successful previews and comments across updates" do
    sign_in_with_access("push")
    branches = %w[main design].map do |name|
      @repository.prototypes.create!(branch_name: name, remote_head_sha: "a" * 40, remote_head_author: "Example Author")
    end
    assert_equal branches.map(&:branch_name).sort, gallery.pluck("branchName").sort
    assert gallery.find { |card| card["branchName"] == "main" }.dig("branch", "defaultLabel")

    branches.each do |branch|
      path = repository_prototype_self_hosted_build_path(@repository.route_id, branch)
      assert_enqueued_jobs 1, queue: "self_hosted_builds" do
        2.times do
          post path
          assert_response :see_other
        end
      end
      build = branch.reload.current_build
      publish(build)
      post repository_prototype_review_comments_path(@repository.route_id, branch),
        params: { review_comment: { build_number: 1, body: "Keep this version", anchor: } }, as: :json
      assert_response :created

      branch.update!(remote_head_sha: "b" * 40)
      card = gallery.find { |item| item["id"] == branch.id.to_s }
      assert_includes card.dig("branch", "preview"), "aaaaaaa"
      assert_includes card.dig("branch", "head"), "bbbbbbb"
      post path
      update = branch.reload.current_build
      assert_equal 2, update.number
      assert_equal 1, selected_version(branch)
      update.update!(state: "failed", self_hosted: true, started_at: Time.current, finished_at: Time.current,
        failure_summary: "Self-hosted build failed")
      assert gallery.find { |item| item["id"] == branch.id.to_s }.dig("branch", "failure")
      assert_enqueued_jobs(1, queue: "self_hosted_builds") { post path }
      publish(update.reload)
      assert_equal 2, selected_version(branch)
      assert_equal 1, selected_version(branch, build: 1)
      assert_equal [ build.id ], branch.review_comments.pluck(:build_id)
    end
    assert_nil branches.first.reload.registered_at
  end

  test "readers see only published branches and cannot refresh or queue a build" do
    sign_in_with_access("pull")
    hidden = @repository.prototypes.create!(branch_name: "draft", remote_head_sha: "a" * 40)
    baseline = @repository.prototypes.create!(branch_name: "main", remote_head_sha: "a" * 40)
    publish(baseline.request_self_hosted_build!)
    baseline.update!(branch_deleted_at: Time.current)
    cards = gallery
    assert_equal [ "main" ], cards.pluck("branchName")
    assert_nil cards.first.dig("branch", "actionPath")
    assert_nil response.parsed_body.dig("data", "refreshBranchesPath")
    assert_equal 1, selected_version(baseline)
    get repository_prototype_path(@repository.route_id, hidden)
    assert_response :not_found
    assert_no_enqueued_jobs do
      post repository_prototype_self_hosted_build_path(@repository.route_id, hidden)
      assert_response :not_found
      post poll_repository_path(@repository.route_id)
      assert_response :not_found
    end
  end

  test "browser requests to refresh and build require CSRF protection" do
    sign_in_with_access("push")
    draft = @repository.prototypes.create!(branch_name: "draft", remote_head_sha: "a" * 40)
    previous = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    assert_no_enqueued_jobs do
      post repository_prototype_self_hosted_build_path(@repository.route_id, draft)
      assert_response :unprocessable_entity
      post poll_repository_path(@repository.route_id)
      assert_response :unprocessable_entity
    end
    assert_empty draft.builds
  ensure
    ActionController::Base.allow_forgery_protection = previous
  end

  private

  def sign_in_with_access(permission)
    payload = repository_payload(2001, "example/prototype")
    stub_github_sign_in(repositories: [ payload ], permissions: { 2001 => permission })
    sign_in_to_hub
    @repository = Repository.find_by!(github_id: 2001)
  end

  def gallery
    get repository_path(@repository.route_id), as: :json
    assert_response :success
    response.parsed_body.fetch("data").fetch("prototypes")
  end

  def selected_version(branch, **options)
    get repository_prototype_path(@repository.route_id, branch, **options), as: :json
    assert_response :success
    response.parsed_body.dig("data", "selectedBuild", "number")
  end

  def publish(build)
    now = Time.current
    build.update!(state: "successful", self_hosted: true, started_at: now, finished_at: now,
      local_package_completed_at: now, artifact_prefix: "builds/#{build.id}", artifact_bytes: 10)
  end

  def anchor
    {
      "schemaVersion" => 1,
      "kind" => "element",
      "route" => { "pathname" => "/", "search" => "", "hash" => "" },
      "selector" => "#save",
      "accessibleName" => "Save",
      "tagName" => "button",
      "selectedText" => "",
      "rect" => { "x" => 20, "y" => 30, "width" => 100, "height" => 32 },
      "viewport" => { "width" => 1_280, "height" => 720, "scrollX" => 0, "scrollY" => 0 },
      "elementOffset" => { "x" => 0.5, "y" => 0.5 }
    }
  end
end
