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
require_relative '../lib/newsman/report'
require_relative '../lib/newsman/issues'
require_relative '../lib/newsman/github'

# A fake Octokit client that records every query it receives and answers
# with counts or search results without touching the network.
class FakeOctokit
  Item = Struct.new(:number, :id, :repository_url)
  Result = Struct.new(:total_count, :items, :incomplete_results, :headers)
  Response = Struct.new(:data, :rels, :headers)
  Link = Struct.new(:get)

  def initialize(results)
    @results = results
    @queries = []
  end

  attr_reader :queries, :last_response

  def self.result(total, numbers, incomplete: false)
    Result.new(total, numbers.map { |number| Item.new(number) }, incomplete)
  end

  def search_issues(query)
    @queries << query
    pages = @results.fetch(query, 0)
    pages = [Result.new(pages, [])] if pages.is_a?(Integer)
    @last_response = pages.reverse_each.reduce(nil) do |following, page|
      Response.new(page, following ? { next: Link.new(following) } : {}, page.headers || {})
    end
    @last_response.data
  end
end

class TestGithub < Minitest::Test
  REPOSITORIES = 'repo:team/one repo:team/two'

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
    client = FakeOctokit.new(reviewed_query => 7, closed_query => 3)
    github = Github.new('token', client: client)
    activity = github.issues_reviewed('volodya-lombrozo', 'repo:objectionary/eo')
    assert_equal 7, activity.reviewed
    assert_equal 3, activity.closed
    assert_equal 'Issues reviewed: 7 (labeled/assigned), 3 closed', activity.to_s
  end

  def test_pull_requests_reviewed_builds_reviewed_by_query
    since = date_one_week_ago(Date.today)
    query = "is:pr reviewed-by:volodya-lombrozo updated:>=#{since} repo:objectionary/eo"
    client = FakeOctokit.new(query => 5)
    github = Github.new('token', client: client)
    assert_equal 5, github.pull_requests_reviewed('volodya-lombrozo', 'repo:objectionary/eo')
  end

  def test_issue_numbers_follow_their_own_search_order
    since = date_one_week_ago(Date.today)
    client = FakeOctokit.new(
      "is:issue involves:dev updated:>=#{since} repo:t/app" => [FakeOctokit.result(3, [47, 9, 20])],
      "is:issue is:closed involves:dev closed:>=#{since} repo:t/app" => [FakeOctokit.result(1, [9])]
    )
    activity = Github.new('token', client: client).issues_reviewed('dev', 'repo:t/app')
    assert_equal 3, activity.reviewed
    assert_equal 1, activity.closed
    assert_equal 'Issues reviewed: 3 [#47, #9, #20] (labeled/assigned), 1 [#9] closed', activity.to_s
  end

  def test_report_keeps_pr_numbers_across_pages
    github = github_with_reviews(FakeOctokit.result(5, [1279, 1273, 797]), FakeOctokit.result(5, [1101, 566]))
    assert_equal 5, github.pull_requests_reviewed('dev', REPOSITORIES)
    activity = github.pull_request_activity('dev', REPOSITORIES)
    additional = ReportItems.new([], [], prs_reviewed: activity)
    report = Report.new('User', 'Developer', 'Project', additional: additional)
    assert_includes report.append_additional('BASE'), 'PRs reviewed: 5 [#1279, #1273, #797, #1101, #566]'
  end

  def test_overlapping_pages_keep_distinct_repositories_with_the_same_number
    first = FakeOctokit::Item.new(7, 11, 'https://api.github.com/repos/team/one')
    other = FakeOctokit::Item.new(7, 12, 'https://api.github.com/repos/team/two')
    github = github_with_reviews(FakeOctokit::Result.new(3, [first, other]), FakeOctokit::Result.new(3, [other.dup]))
    assert_equal '3 [team/one#7, team/two#7, ...]', github.pull_request_activity('dev', REPOSITORIES).to_s
  end

  def test_truncated_search_keeps_total_and_marks_missing_numbers
    github = github_with_reviews(FakeOctokit.result(7, [81, 5]))
    assert_equal '7 [#81, #5, ...]', github.pull_request_activity('dev', REPOSITORIES).to_s
  end

  def test_exhausted_quota_does_not_fetch_the_next_page
    page = FakeOctokit.result(2, [15])
    page.headers = { 'X-RateLimit-Remaining' => '0' }
    github = github_with_reviews(page, FakeOctokit.result(2, [9]))
    assert_equal '2 [#15, ...]', github.pull_request_activity('dev', REPOSITORIES).to_s
  end

  def test_incomplete_search_is_marked_even_when_counts_match
    github = github_with_reviews(FakeOctokit.result(2, [12]), FakeOctokit.result(2, [3], incomplete: true))
    assert_equal '2 [#12, #3, ...]', github.pull_request_activity('dev', REPOSITORIES).to_s
  end

  def test_empty_search_keeps_a_zero_count_without_brackets
    github = github_with_reviews(FakeOctokit.result(0, []))
    activity = github.pull_request_activity('dev', REPOSITORIES)
    assert_equal '0', activity.to_s
    refute ReportItems.new([], [], prs_reviewed: activity).empty?
  end

  private

  def github_with_reviews(*pages)
    query = "is:pr reviewed-by:dev updated:>=#{date_one_week_ago(Date.today)} #{REPOSITORIES}"
    Github.new('token', client: FakeOctokit.new(query => pages))
  end
end
