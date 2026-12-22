class AddGithubDeploymentIdToPreviews < ActiveRecord::Migration[8.1]
  def change
    # The GitHub deployment currently showing this preview on its pull
    # request - see PreviewGithubReporter. A bigint, as GitHub's ids are.
    add_column :previews, :github_deployment_id, :bigint
  end
end
