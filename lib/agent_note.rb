# frozen_string_literal: true

require "json"
require "yaml"

# Posts an agent-board note. The author is stamped from the workflow file
# name, or from the signed-in GitHub login when no workflow is running.
# A draft that already names an author is rejected.
class AgentNote
  class Error < StandardError; end

  YAML_FENCE = /```ya?ml\s*\n(.*?)```/m

  def self.nickname(env: ENV, login: nil)
    ref = env["GITHUB_WORKFLOW_REF"].to_s
    if (match = ref.match(%r{workflows/([^/@]+)\.ya?ml@}))
      return "@#{match[1]}"
    end

    name = login&.call.to_s.strip.sub(/\A@/, "")
    raise Error, "no workflow file and no GitHub login" if name.empty? || name.match?(/\s/)

    "@#{name}"
  end

  def self.stamp(body, author)
    blocks = body.scan(YAML_FENCE)
    raise Error, "draft needs exactly one yaml block" unless blocks.one?

    yaml = blocks[0][0]
    data = YAML.safe_load(yaml, permitted_classes: [], aliases: false)
    raise Error, "yaml block must be a mapping" unless data.is_a?(Hash)
    raise Error, "draft sets its own author" if data.keys.any? { |key| key.to_s.casecmp("author").zero? }

    stamped = "author: #{author.inspect}\n#{yaml.sub(/\A\n*/, "")}"
    body.sub(YAML_FENCE, "```yaml\n#{stamped}```")
  end

  def self.post(title:, body:, env: ENV, login: nil, poster: nil)
    author = nickname(env: env, login: login)
    stamped = stamp(body, author)
    (poster || method(:discuss)).call(title, stamped)
  end

  def self.discuss(title, body)
    raise Error, "title is required" if title.to_s.strip.empty?

    repository = ENV.fetch("GITHUB_REPOSITORY") { `gh repo view --json nameWithOwner --jq .nameWithOwner`.strip }
    raise Error, "cannot resolve the repository" if repository.empty?

    owner, name = repository.split("/", 2)
    payload = gh_graphql(<<~GRAPHQL, owner: owner, name: name)
      query($owner: String!, $name: String!) {
        repository(owner: $owner, name: $name) {
          id
          discussionCategories(first: 50) { nodes { id name } }
        }
      }
    GRAPHQL
    repo = payload.dig("data", "repository") || {}
    category = Array(repo.dig("discussionCategories", "nodes")).find { |node| node["name"] == "Agent Board" }
    raise Error, "Agent Board category is missing" unless category

    created = gh_graphql(<<~GRAPHQL, repository_id: repo["id"], category_id: category["id"], title: title, body: body)
      mutation($repository_id: ID!, $category_id: ID!, $title: String!, $body: String!) {
        createDiscussion(input: { repositoryId: $repository_id, categoryId: $category_id, title: $title, body: $body }) {
          discussion { url }
        }
      }
    GRAPHQL
    created.dig("data", "createDiscussion", "discussion", "url")
  end

  def self.gh_graphql(query, **variables)
    args = [ "gh", "api", "graphql", "-f", "query=#{query}" ]
    variables.each { |key, value| args.push("-f", "#{key}=#{value}") }
    output = IO.popen(args, &:read)
    raise Error, "gh graphql failed" unless $?.success?

    JSON.parse(output)
  end
end
