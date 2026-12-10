require "test_helper"

class AccountTest < ActiveSupport::TestCase
  test "an account needs a name" do
    refute Account.new.valid?, "an account without a name must not be valid"
    assert_equal "Example", Account.create!(name: "Example").reload.name
    assert_database_refuses(ActiveRecord::NotNullViolation) { Account.insert_all!([ { name: nil } ]) }
  end

  test "memberships have only the owner and member roles" do
    assert_includes Account::Membership.attribute_names, "role", "the role is stored on the membership"
    assert_equal %w[ member owner ], Account::Membership.roles.keys.sort

    account = Account.create!(name: "Example")
    user = User.create!(oidc_sub: "member")
    assert_not account.memberships.build(user:, role: "other").valid?
    assert_database_refuses(ActiveRecord::NotNullViolation) do
      Account::Membership.insert_all!([ { account_id: account.id, user_id: user.id, role: nil } ])
    end
    assert_database_refuses(ActiveRecord::StatementInvalid) do
      Account::Membership.insert_all!([ { account_id: account.id, user_id: user.id, role: "other" } ])
    end
  end

  test "accounts group workspaces and users through independent memberships" do
    first, second = %w[ First Second ].map { |name| Account.create!(name:) }
    owner = User.create!(oidc_sub: "owner")
    member = User.create!(oidc_sub: "member")
    workspace = first.workspaces.create!(name: "Shared")
    second.workspaces.create!(name: "Shared")
    assert first.memberships.create!(user: owner, role: :owner).owner?
    assert first.memberships.create!(user: member, role: :member).member?
    assert second.memberships.create!(user: member, role: :owner).owner?

    assert_equal first, workspace.reload.account
    assert_equal [ workspace ], first.workspaces.to_a
    assert_equal [ owner.id, member.id ].sort, first.users.ids.sort
    assert_equal [ first.id, second.id ].sort, member.accounts.ids.sort
    assert_empty workspace.memberships
  end

  test "workspace access and sign-in do not require or follow account membership" do
    owner = User.create!(oidc_sub: "legacy-owner")
    other = User.create!(oidc_sub: "account-only")
    account = Account.create!(name: "Example")
    shared = account.workspaces.create!(name: "Household")
    shared.memberships.create!(user: owner, role: "owner")
    account.memberships.create!(user: other, role: "member")

    personal = owner.personal_workspace
    assert_nil personal.reload.account_id
    assert_equal personal, owner.workspace_for(nil)
    assert_equal shared, owner.workspace_for(shared.id)
    assert_equal other.personal_workspace, other.workspace_for(shared.id)
    assert_empty owner.accounts
  end

  test "the database rejects duplicate account memberships regardless of role" do
    user = User.create!(oidc_sub: "member")
    account = Account.create!(name: "Example")
    account.memberships.create!(user:, role: :owner)
    assert_database_refuses(ActiveRecord::RecordNotUnique) do
      Account::Membership.insert_all!([ { account_id: account.id, user_id: user.id, role: "member" } ])
    end
  end

  test "the database refuses orphaned memberships and workspaces" do
    user = User.create!(oidc_sub: "member")
    account = Account.create!(name: "Example")
    assert_database_refuses(ActiveRecord::InvalidForeignKey) do
      Account::Membership.insert_all!([ { account_id: -1, user_id: user.id, role: "member" } ])
    end
    assert_database_refuses(ActiveRecord::InvalidForeignKey) do
      Account::Membership.insert_all!([ { account_id: account.id, user_id: -1, role: "member" } ])
    end
    assert_database_refuses(ActiveRecord::InvalidForeignKey) do
      Workspace.insert_all!([ { name: "Orphan", account_id: -1 } ])
    end
  end

  private
    def assert_database_refuses(error, &block)
      assert_raises(error) { Account.transaction(requires_new: true, &block) }
    end
end
