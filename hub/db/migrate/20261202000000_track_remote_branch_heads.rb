class TrackRemoteBranchHeads < ActiveRecord::Migration[8.1]
  def change
    add_column :prototypes, :remote_head_sha, :string
    add_column :prototypes, :remote_head_author, :string
    add_column :builds, :self_hosted_requested_at, :datetime
  end
end
