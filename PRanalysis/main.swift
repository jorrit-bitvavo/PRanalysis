//
//  main.swift
//  PRanalysis
//
//  Created by Jorrit van Asselt on 10/02/2026.
//

import Foundation

// MARK: - Setup/config
/// while iterating on this code, lower the value of `maxPRsToAnalyzeForTesting` to prevent getting rate-limited too soon
let maxPRsToAnalyzeForTesting = 10

let repoName = "frontend-app-next"

// used to query github api
let startDateOfRange = "2026-01-01"
let endDateOfRange = "2026-02-10"


let dateFormatter: DateFormatter = {
    let dateFormatter = DateFormatter()
    dateFormatter.timeZone = TimeZone(identifier: "nl_NL")
    dateFormatter.dateFormat = "yyyMMdd-HH:mm:ss"
    return dateFormatter
}()

let outputCSVFileName = "pranalysis-\(dateFormatter.string(from: .now))\(repoName).csv"

let env = ProcessInfo.processInfo.environment
guard let token = env["GITHUB_TOKEN"],
      token.count > 0,
      token != "replace_with_your_actual_token"
else
{
    print("GITHUB_TOKEN not set as env variable. You need to set it to your personal access token to fetch PR data from GitHub. If you are running from Xcode, simplify your development cycle by setting the environment variable value manually in the scheme editor under 'Environment Variables'. Exiting now, bye.")
    exit(1)
}


let decoder = JSONDecoder()
decoder.dateDecodingStrategy = .iso8601

// MARK: - actual work
try await main()

// MARK: -
 func main() async throws
{
    
    var allPRs: [PullRequestSearchItem] = []
    
    let page = 1
    let first = try await fetchPRSearchPage(token: token, page: page)
    
    if first.incompleteResults
    {
        print("Warning: GitHub returned incomplete_results=true (results may be partial).")
    }
    
    allPRs.append(contentsOf: first.items)
    
    let totalCount = first.totalCount
    let maxSearchResults = 1000
    let effectiveTotal = min(totalCount, maxSearchResults)
    let totalPages = Int(ceil(Double(effectiveTotal) / 100.0))
    
    if totalCount > maxSearchResults
    {
        print("Warning: GitHubn Search API caps results at 1000. Split the query by smaller date ranges to fetch all PRs. This solutionw as cobbled together quickly, so not coverin the case for over 1000 PRs. Feel free to adjust to code :) .")
    }
    
    if totalPages > 1
    {
        for aPage in 2...totalPages
        {
            let pageResponse = try await fetchPRSearchPage(token: token, page: aPage)
            allPRs.append(contentsOf: pageResponse.items)
        }
    }
    
    // Sanity check: unique by number
    let uniquePRsByNumber = Dictionary(grouping: allPRs, by: \.number).mapValues { $0[0] }
    allPRs = uniquePRsByNumber.values.sorted { $0.number < $1.number }
    
    print("Fetched \(allPRs.count) PRs (total_count reported: \(totalCount))")
    
    /// counter to stop getting details when reaching maxPRsToAnalyzeForTesting
    var completedPRDetails = 0
    
    var csv = "pr_number,title,creator,approver,created_at,approved_at,minutes_to_approval"
    func csvEscape(_ value: String) -> String
    {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }
    
    let total = allPRs.count
    for aPR in allPRs
    {
        let reviews = try await getReviewsForPR(number: aPR.number, token: token)
        
        if let approval = firstApproval(from: reviews)
        {
            let minutes = approval.date.timeIntervalSince(aPR.createdAt) / 60.0
            csv += "\n"
            csv += [String(aPR.number),
                    csvEscape(aPR.title),
                    csvEscape(aPR.user.login),
                    csvEscape(approval.approver),
                    aPR.createdAt.ISO8601Format(),
                    approval.date.ISO8601Format(),
                    String(format: "%.2f", minutes)
            ].joined(separator: ",")
        }
        else
        {
            csv += "\n"
            csv += [String(aPR.number),
                    csvEscape(aPR.title),
                    csvEscape(aPR.user.login),
                    "",
                    aPR.createdAt.ISO8601Format(),
                    "",
                    ""
            ].joined(separator: ",")
        }
        completedPRDetails += 1
        if completedPRDetails >= maxPRsToAnalyzeForTesting {  break }
        printProgress(current: completedPRDetails, total: total)
    }
    
    let fileURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(outputCSVFileName)
    
    try csv.write(to: fileURL,
                  atomically: true,
                  encoding: .utf8)
    
    print("CSV file written to \(fileURL.path)")
}

func fetchPRSearchPage(token: String, page: Int) async throws -> PullRequestSearchResponse
{
    let url = URL(
        string: """
        https://api.github.com/search/issues?q=repo:bitvavo/\(repoName)+is:pr+created:\(startDateOfRange)..\(endDateOfRange)&per_page=100&page=\(page)
        """
    )!

    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

    let (data, response) = try await URLSession.shared.data(for: request)

    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode)
    {
        let body = String(decoding: data, as: UTF8.self)
        throw NSError(domain: "GitHub", code: http.statusCode, userInfo: ["body": body])
    }

    return try decoder.decode(PullRequestSearchResponse.self, from: data)
}

func getReviewsForPR(number: Int, token: String) async throws -> [PullRequestReview]
{
    let url = URL(string: "https://api.github.com/repos/bitvavo/\(repoName)/pulls/\(number)/reviews?per_page=1000")!

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

    let (data, response) = try await URLSession.shared.data(for: request)

    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode)
    {
        let body = String(decoding: data, as: UTF8.self)
        throw NSError(domain: "GitHub", code: http.statusCode, userInfo: ["body": body])
    }

    return try decoder.decode([PullRequestReview].self, from: data)
}

func firstApproval(from reviews: [PullRequestReview]) -> (date: Date, approver: String)?
{
    let approvals: [(Date, String)] = reviews.compactMap
    {
        guard $0.state.uppercased() == "APPROVED", let date = $0.submittedAt
        else { return nil }

        return (date, $0.user.login)
    }

    return approvals.min { $0.0 < $1.0 }
}

// MARK: -
func printProgress(current: Int, total: Int, width: Int = 40)
{
    guard total > 0 else { return }

    let progress = Double(current) / Double(total)
    let filled = Int(Double(width) * progress)
    let empty = width - filled
    let percent = Int(progress * 100)

    let bar = String(repeating: "=", count: filled)
            + String(repeating: " ", count: empty)

    let line = String(format: "\r[%@] %3d%% (%d/%d)", bar, percent, current, total)

    FileHandle.standardOutput.write(line.data(using: .utf8)!)
}


// MARK: -
struct PullRequestSearchResponse: Decodable
{
    let totalCount: Int
    let incompleteResults: Bool
    let items: [PullRequestSearchItem]

    enum CodingKeys: String, CodingKey
    {
        case totalCount = "total_count"
        case incompleteResults = "incomplete_results"
        case items
    }
}

struct PullRequestSearchItem: Decodable
{
    let number: Int
    let title: String
    let user: User
    let createdAt: Date
    let updatedAt: Date
    let closedAt: Date?
    let pullRequest: PullRequestLink

    enum CodingKeys: String, CodingKey
    {
        case number
        case title
        case user
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case closedAt = "closed_at"
        case pullRequest = "pull_request"
    }

    struct User: Decodable
    {
        let login: String
    }

    struct PullRequestLink: Decodable
    {
        let url: URL
    }
}

struct PullRequestReview: Decodable
{
    let state: String
    let submittedAt: Date?
    let user: User

    enum CodingKeys: String, CodingKey
    {
        case state
        case submittedAt = "submitted_at"
        case user
    }

    struct User: Decodable
    {
        let login: String
    }
}
