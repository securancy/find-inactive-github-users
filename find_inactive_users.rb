require "csv"
require "octokit"
require 'optparse'
require 'optparse/date'
require 'time'

class InactiveMemberSearch
  attr_accessor :organization, :members, :repositories, :date, :unrecognized_authors

  def initialize(options={})
    @client = options[:client]
    if options[:check]
      check_rate_limit
      exit 0
    end

    raise(OptionParser::MissingArgument) if options[:organization].nil? || options[:date].nil?

    @date = options[:date]
    @cutoff_time = Time.parse(@date)
    @organization = options[:organization]
    @unrecognized_authors = []

    # Calculate time window for reporting
    @days_in_window = ((Time.now - @cutoff_time) / 86400).to_i
    @months_in_window = (@days_in_window / 30.4).round

    organization_members
    organization_repositories
    member_activity
  end

  def check_rate_limit
    info "Rate limit: #{@client.rate_limit.remaining}/#{@client.rate_limit.limit}\n"
  end

  private

  def info(message)
    $stdout.print message
  end

  def member_email(login)
    email = @client.user(login)[:email] || ""
    info "Fetched email for #{login}: #{email.empty? ? '[BLANK]' : email} (rate limit remaining: #{@client.rate_limit.remaining})\n"
    email
  rescue => e
    info "Error fetching email for #{login}: #{e.message}\n"
    ""
  end

  def organization_members
    info "Finding #{@organization} members "
    @members = @client.organization_members(@organization).collect do |m|
      {
        login: m["login"],
        email: member_email(m["login"]),
        active: false,
        last_active: nil
      }
    end
    info "#{@members.length} members found.\n"
  end

  def organization_repositories
    info "Gathering a list of repositories..."
    @repositories = @client.organization_repositories(@organization).collect do |repo|
      repo["full_name"]
    end
    info "#{@repositories.length} repositories discovered\n"
  end

  def add_unrecognized_author(author)
    @unrecognized_authors << author
  end

  def update_activity(login, timestamp)
    member = @members.find { |m| m[:login] == login }
    if member
      activity_time = timestamp.is_a?(Time) ? timestamp : Time.parse(timestamp.to_s)
      if member[:last_active].nil? || activity_time > member[:last_active]
        member[:last_active] = activity_time
        member[:active] = true
      end
    end
  end

  def commit_activity(repo)
    info "...commits"
    begin
      @client.commits_since(repo, @date).each do |commit|
        if commit["author"].nil?
          add_unrecognized_author(commit[:commit][:author])
          next
        end
        update_activity(commit["author"]["login"], commit["commit"]["author"]["date"])
      end
    rescue Octokit::Conflict, Octokit::NotFound
      info "...no commits"
    end
  end

  def issue_activity(repo)
    info "...issues"
    begin
      @client.list_issues(repo, { :since => @date }).each do |issue|
        next if issue["user"].nil?
        update_activity(issue["user"]["login"], issue["created_at"])
      end
    rescue Octokit::NotFound
      info "...no access to issues..."
    end
  end

  def issue_comment_activity(repo)
    info "...issue comments"
    begin
      @client.issues_comments(repo, { :since => @date }).each do |comment|
        next if comment["user"].nil?
        update_activity(comment["user"]["login"], comment["created_at"])
      end
    rescue Octokit::NotFound
      info "...no access to issue comments..."
    end
  end

  def pr_comment_activity(repo)
    info "...PR comments"
    begin
      @client.pull_requests_comments(repo, { :since => @date }).each do |comment|
        next if comment["user"].nil?
        update_activity(comment["user"]["login"], comment["created_at"])
      end
    rescue Octokit::NotFound, Octokit::Forbidden
      info "...no access to PR comments..."
    end
  end

  def pr_review_activity(repo)
    info "...PR reviews"
    begin
      @client.pull_requests(repo, state: 'all', sort: 'updated', direction: 'desc').each do |pr|
        break if pr.updated_at < @cutoff_time

        @client.pull_request_reviews(repo, pr.number).each do |review|
          next if review["user"].nil?
          review_time = review["submitted_at"] || pr.updated_at
          update_activity(review["user"]["login"], review_time)
        end
      end
    rescue Octokit::NotFound, Octokit::Forbidden
      info "...no access to PR reviews..."
    end
  end

  def member_activity
    @repos_completed = 0
    info "Analyzing activity for #{@members.length} members and #{@repositories.length} repos for #{@organization}\n"

    @repositories.each do |repo|
      info "rate limit remaining: #{@client.rate_limit.remaining} "
      info "analyzing #{repo} "

      commit_activity(repo)
      issue_activity(repo)
      issue_comment_activity(repo)
      pr_comment_activity(repo)
      pr_review_activity(repo)

      @repos_completed += 1
      info "...#{@repos_completed}/#{@repositories.length} repos completed\n"
    end

    output_file = "#{@organization}_activity_report_since_#{@date}.csv"
    CSV.open(output_file, "wb") do |csv|
      csv << ["GitHub username", "Email", "Status", "Last activity", "Activity details"]

      @members.each do |member|
        if member[:active]
          status = "Active"
          last_active_str = member[:last_active].strftime("%Y-%m-%d %H:%M UTC")

          # Calculate exact days since their last activity
          inactive_days = ((Time.now - member[:last_active]) / 86400).to_i
          details = inactive_days == 0 ? "Active today" : "Inactive for #{inactive_days} days"
        else
          status = "Inactive"
          last_active_str = "None detected"
          details = "No activity ever"
        end

        csv << [member[:login], member[:email], status, last_active_str, details]
      end
    end
    info "\nSaved report to: #{output_file}\n"
  end
end

options = {}
OptionParser.new do |opts|
  opts.banner = "#{$0} - Find and output inactive members in an organization"
  opts.on('-c', '--check', "Check connectivity") { |c| options[:check] = c }
  opts.on('-d', '--date MANDATORY', Date, "Cutoff date") { |d| options[:date] = d.to_s }
  opts.on('-o', '--organization MANDATORY', String, "Org to scan") { |o| options[:organization] = o }
end.parse!

client = Octokit::Client.new
client.auto_paginate = true
client.per_page = 100

options[:client] = client
InactiveMemberSearch.new(options)