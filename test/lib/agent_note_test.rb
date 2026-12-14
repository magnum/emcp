# frozen_string_literal: true

require "test_helper"
require_relative "../../lib/agent_note"

class AgentNoteTest < ActiveSupport::TestCase
  DRAFT = <<~BODY
    ```yaml
    to: "@magnum"
    files:
      - README.md
    commit: abc123
    ```

    The two rows were the same.
  BODY

  test "a workflow file name becomes the nickname" do
    env = { "GITHUB_WORKFLOW_REF" => "magnum/emcp/.github/workflows/housekeeping.yml@refs/heads/main" }

    assert_equal "@housekeeping", AgentNote.nickname(env: env)
  end

  test "outside a workflow the nickname is the GitHub login" do
    assert_equal "@magnum", AgentNote.nickname(env: {}, login: -> { "magnum" })
  end

  test "a draft that sets its own author is rejected" do
    drafted = DRAFT.sub("to:", "author: \"@housekeeping\"\nto:")

    error = assert_raises(AgentNote::Error) { AgentNote.stamp(drafted, "@housekeeping") }
    assert_equal "draft sets its own author", error.message
  end

  test "stamping writes the author and leaves the rest of the draft" do
    stamped = AgentNote.stamp(DRAFT, "@housekeeping")

    assert_includes stamped, "author: \"@housekeeping\"\n"
    assert_includes stamped, "to: \"@magnum\"\n"
    assert_includes stamped, "The two rows were the same."
    assert_equal 1, stamped.scan(/```yaml/).size
  end
end
