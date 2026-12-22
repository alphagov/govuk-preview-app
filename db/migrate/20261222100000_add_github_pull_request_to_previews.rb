class AddGithubPullRequestToPreviews < ActiveRecord::Migration[8.1]
  def change
    # The pull request a preview was created for, if it was created from
    # one - see GithubPullRequestHandler.
    change_table :previews, bulk: true do |t|
      t.string :github_repo
      t.integer :github_pr_number
    end
  end
end
