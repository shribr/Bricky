import XCTest
@testable import Bricky

/// Community is switched off (`AppConfig.communityEnabled == false`) until the
/// app has report-post, block-user and moderation tools (App Store guideline
/// 1.2). These tests prove that, with the switch off, no tab, sidebar entry,
/// Home card, search result, help article, tip or tour page leads to Community.
/// The Community code itself stays and is covered by `SprintJCommunityTests`.
@MainActor
final class CommunitySwitchTests: XCTestCase {

    func testCommunitySwitchIsOff() {
        XCTAssertFalse(AppConfig.communityEnabled)
    }

    // MARK: - Navigation

    func testIPhoneTabBarHasNoFeedTab() {
        let tabs = MainTabView.Tab.visibleTabs()
        XCTAssertFalse(tabs.contains(.feed))
        XCTAssertEqual(tabs, [.home, .sets, .games])
    }

    func testIPhoneTabBarShowsFeedWhenSwitchedOn() {
        XCTAssertEqual(MainTabView.Tab.visibleTabs(communityEnabled: true), [.home, .sets, .feed, .games])
    }

    func testIPadSidebarHasNoCommunityEntry() {
        let tabs = AdaptiveSplitView.SidebarTab.visibleCases()
        XCTAssertFalse(tabs.contains(.community))
        XCTAssertFalse(tabs.map(\.rawValue).contains("Community"))
        XCTAssertEqual(tabs.count, AdaptiveSplitView.SidebarTab.allCases.count - 1)
    }

    func testIPadSidebarShowsCommunityWhenSwitchedOn() {
        XCTAssertTrue(AdaptiveSplitView.SidebarTab.visibleCases(communityEnabled: true).contains(.community))
    }

    /// The Home Community card renders only when `AppFeature.community` is available.
    func testHomeCommunityCardIsHidden() {
        XCTAssertFalse(AppFeature.community.isAvailable())
        XCTAssertTrue(AppFeature.community.isAvailable(communityEnabled: true))
    }

    func testAvailableFeaturesExcludeCommunity() {
        XCTAssertFalse(AppFeature.availableCases().contains(.community))
        XCTAssertEqual(AppFeature.availableCases().count, AppFeature.allCases.count - 1)
        XCTAssertTrue(AppFeature.availableCases(communityEnabled: true).contains(.community))
    }

    // MARK: - Search

    func testNoSearchResultLeadsToCommunity() {
        let queries = ["community", "feed", "follow", "comment", "posts", "share builds",
                       "sign in", "apple", "account", "profile", "builders"]
        let staticCategories: Set<AppSearchCategory> = [.feature, .setting, .helpArticle, .tutorial, .tip]

        for query in queries {
            for group in AppSearchService.shared.search(query) {
                for result in group.results {
                    let entry = result.entry
                    XCTAssertNotEqual(entry.destination, .feature(.community),
                                      "\"\(query)\" returned a result that opens Community")
                    XCTAssertNotEqual(entry.destination, .setting(.account),
                                      "\"\(query)\" returned the Community sign-in setting")
                    guard staticCategories.contains(entry.category) else { continue }
                    let text = "\(entry.title) \(entry.body) \(entry.breadcrumb ?? "")"
                    XCTAssertFalse(text.localizedCaseInsensitiveContains("community"),
                                   "\"\(query)\" returned \"\(entry.title)\", which mentions Community")
                }
            }
        }
    }

    // MARK: - Help, Tips and Tour

    func testHelpHasNoCommunitySection() {
        XCTAssertFalse(helpSections.contains { $0.isCommunity })
        XCTAssertFalse(helpSections.map(\.title).contains("Community"))
        XCTAssertTrue(allHelpSections.contains { $0.isCommunity }, "The Community section stays in code")
        for section in helpSections {
            for item in section.items {
                XCTAssertFalse(item.answer.localizedCaseInsensitiveContains("community"),
                               "Help answer \"\(item.question)\" mentions Community")
            }
        }
    }

    func testTipsHaveNoCommunityTip() {
        XCTAssertFalse(FeatureTipInfo.all.contains { $0.isCommunity })
        for tip in FeatureTipInfo.all {
            XCTAssertFalse("\(tip.title) \(tip.detail)".localizedCaseInsensitiveContains("community"),
                           "Tip \"\(tip.title)\" mentions Community")
        }
    }

    func testWelcomeTourHasNoCommunityPage() {
        XCTAssertEqual(ReplayOnboardingView.pages.count, ReplayOnboardingView.allPages.count)
        for page in ReplayOnboardingView.pages {
            XCTAssertFalse(page.isCommunity)
            XCTAssertFalse("\(page.title) \(page.description)".localizedCaseInsensitiveContains("community"),
                           "Tour page \"\(page.title)\" mentions Community")
        }
    }
}
