#!/usr/bin/env ruby
# frozen_string_literal: true

# Copyright (c) 2024 Volodya Lombrozo
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the 'Software'), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED 'AS IS', WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

require 'minitest/autorun'
require 'date'
require_relative '../lib/newsman/issues'
require_relative '../lib/newsman/github'

# A fake Octokit client that records every query it receives and answers
# with a canned total_count, so we can assert on the query strings we build
# without touching the network.
class FakeOctokit
  Result = Struct.new(:total_count, :items)

  Label = Struct.new(:name)

  def initialize(counts, items: {}, labels: {})
    @counts = counts
    @items = items
    @labels = labels
    @queries = []
    @label_requests = []
  end

  attr_reader :queries, :label_requests

  def labels(repository, page:, per_page:)
    @label_requests << [repository, page, per_page]
    @labels.fetch(repository, []).slice((page - 1) * per_page, per_page).to_a.map { |name| Label.new(name) }
  end

  def search_issues(query)
    @queries << query
    Result.new(@counts.fetch(query, 0), @items.fetch(query, []))
  end
end

class TestGithub < Minitest::Test
  def test_issues_fallback_only_for_repositories_without_soon
    since = Date.today.prev_year.strftime('%Y-%m-%d')
    prefix = "is:issue is:open assignee:author created:>=#{since}"
    soon = "#{prefix} repo:example/planned label:soon"
    fallback = "#{prefix} repo:example/unlabelled no:label"
    client = mixed_planning_client(soon, fallback)
    github = Github.new('token', client: client)
    issues = github.issues('author', 'repo:example/planned repo:example/unlabelled')
    assert_equal %w[1 3], issues.map(&:number)
    assert_equal [soon, fallback], client.queries
  end

  def test_issues_checks_later_label_pages
    since = Date.today.prev_year.strftime('%Y-%m-%d')
    query = "is:issue is:open assignee:author created:>=#{since} repo:example/planned label:soon"
    client = FakeOctokit.new({}, items: { query => [fake_issue('planned', 1, ['soon'])] },
                                 labels: { 'example/planned' => Array.new(100) { |i| "label#{i}" } + ['soon'] })
    github = Github.new('token', client: client)
    assert_equal ['1'], github.issues('author', 'repo:example/planned').map(&:number)
    assert_equal [['example/planned', 1, 100], ['example/planned', 2, 100]], client.label_requests
    assert_equal [query], client.queries
  end

  def test_existing_soon_label_with_no_assigned_soon_issues_does_not_fallback
    since = Date.today.prev_year.strftime('%Y-%m-%d')
    query = "is:issue is:open assignee:author created:>=#{since} repo:example/planned label:soon"
    client = FakeOctokit.new({}, labels: { 'example/planned' => ['soon'] })
    github = Github.new('token', client: client)
    assert_empty github.issues('author', 'repo:example/planned')
    assert_equal [query], client.queries
  end

  def mixed_planning_client(soon, fallback)
    items = {
      soon => [fake_issue('planned', 1, ['soon']), fake_issue('planned', 2, [])],
      fallback => [fake_issue('unlabelled', 3, []), fake_issue('unlabelled', 4, ['bug'])]
    }
    labels = { 'example/planned' => ['soon'], 'example/unlabelled' => ['bug'] }
    FakeOctokit.new({}, items: items, labels: labels)
  end

  def fake_issue(repository, number, labels)
    Struct.new(:title, :repository_url, :number, :user, :body, :html_url, :labels).new(
      'Title', "https://api.github.com/repos/example/#{repository}", number,
      Struct.new(:login).new('author'), 'Body', "https://github.com/example/#{repository}/issues/#{number}",
      labels.map { |label| FakeOctokit::Label.new(label) }
    )
  end

  def test_issues_reviewed_builds_involves_and_closed_queries
    client = FakeOctokit.new({})
    github = Github.new('token', client: client)
    github.issues_reviewed('volodya-lombrozo', 'repo:objectionary/eo')
    assert(client.queries.any? { |q| q.include?('is:issue') && q.include?('involves:volodya-lombrozo') })
    assert(client.queries.any? do |q|
      q.include?('is:issue') && q.include?('is:closed') && q.include?('involves:volodya-lombrozo')
    end)
  end

  def test_issues_reviewed_returns_reviewed_and_closed_counts
    since = date_one_week_ago(Date.today)
    reviewed_query = "is:issue involves:volodya-lombrozo updated:>=#{since} repo:objectionary/eo"
    closed_query = "is:issue is:closed involves:volodya-lombrozo closed:>=#{since} repo:objectionary/eo"
    client = FakeOctokit.new({ reviewed_query => 7, closed_query => 3 })
    github = Github.new('token', client: client)
    activity = github.issues_reviewed('volodya-lombrozo', 'repo:objectionary/eo')
    assert_equal 7, activity.reviewed
    assert_equal 3, activity.closed
    assert_equal 'Issues reviewed: 7 (labeled/assigned), 3 closed', activity.to_s
  end

  def test_pull_requests_reviewed_builds_reviewed_by_query
    since = date_one_week_ago(Date.today)
    query = "is:pr reviewed-by:volodya-lombrozo updated:>=#{since} repo:objectionary/eo"
    client = FakeOctokit.new({ query => 5 })
    github = Github.new('token', client: client)
    assert_equal 5, github.pull_requests_reviewed('volodya-lombrozo', 'repo:objectionary/eo')
  end
end
