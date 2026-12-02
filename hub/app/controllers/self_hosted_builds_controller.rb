# Accepts an explicit request to build the latest synchronized branch head.
class SelfHostedBuildsController < ApplicationController
  rescue_from GithubClient::Error, with: -> { head :service_unavailable }

  # @route POST /repositories/:repository_github_id/prototypes/:prototype_id/self_hosted_build (repository_prototype_self_hosted_build)
  def create
    repository = Repository.find_by_route_id!(params[:repository_github_id])
    return head :not_found unless repository.self_hosted? &&
      repository.authorization.authorized?(Current.user, minimum: :write, fresh: true, configuration: GithubAppConfiguration.current)

    repository.prototypes.find(params[:prototype_id]).request_self_hosted_build!
    redirect_to repository_path(repository.route_id), status: :see_other
  end
end
