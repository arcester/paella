import Foundation
import Testing
@testable import PaellaCore

private func proc(_ pid: Int32, _ path: String, cpu: Double, gpu: Double? = 0) -> ProcessSample {
    ProcessSample(key: ProcessKey(pid: pid, start: 1), name: (path as NSString).lastPathComponent, path: path, cpu: cpu, gpu: gpu)
}


@Test func groupsHelpersWithOutermostAppAndAppliesExclusions() {
    let samples = [
        proc(1, "/Applications/LM Studio.app/Contents/MacOS/LM Studio", cpu: 0.3),
        proc(2, "/Applications/LM Studio.app/Contents/Frameworks/LM Studio Helper.app/Contents/MacOS/LM Studio Helper", cpu: 0.6),
        proc(3, "/opt/homebrew/bin/ffmpeg", cpu: 3.5),
        proc(4, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", cpu: 2), // protected
        proc(5, "/Applications/Safari.app/Contents/MacOS/Safari", cpu: 1.5),             // frontmost
        proc(6, "/usr/local/bin/ollama", cpu: 0.1, gpu: 0.7),                              // GPU-heavy
        proc(7, "/usr/bin/python3", cpu: 0.5),                                             // below threshold
    ]
    var p = SelectionPolicy()
    p.excludedBundlePaths = ["/Applications/Safari.app"]
    let groups = TargetSelector.groups(samples)
    #expect(groups.first?.name == "ffmpeg") // most demanding first
    #expect(groups.first { $0.name == "Finder" }?.isProtected == true)
    var names = Set(TargetSelector.select(groups, policy: p).map(\.name))
    #expect(names == ["LM Studio", "ffmpeg", "ollama"])

    p.exclusions = ["FFMPEG", "ollama"]
    names = Set(TargetSelector.select(groups, policy: p).map(\.name))
    #expect(names == ["LM Studio"])
}

@Test func throttledGroupsAreSticky() {
    let starved = [proc(3, "/opt/homebrew/bin/ffmpeg", cpu: 0.01)]
    var p = SelectionPolicy()
    let groups = TargetSelector.groups(starved)
    #expect(TargetSelector.select(groups, policy: p).isEmpty)
    p.activeGroups = ["3-1"]
    #expect(TargetSelector.select(groups, policy: p).map(\.name) == ["ffmpeg"])
}

@Test func sameNamedAppsShareOneGroup() {
    let groups = TargetSelector.groups([
        proc(1, "/Applications/Claude.app/Contents/MacOS/Claude", cpu: 0.4),
        proc(2, "/Users/me/Library/Application Support/Claude/claude-code/1/claude.app/Contents/MacOS/claude", cpu: 0.9),
    ])
    #expect(groups.map(\.name) == ["Claude"])
    #expect(groups.first?.bundles.count == 2)
    var p = SelectionPolicy()
    p.excludedBundlePaths = ["/Applications/Claude.app"] // frontmost: covers the merged group
    #expect(TargetSelector.select(groups, policy: p).isEmpty)
}

@Test func frontmostIsMatchedByPIDWhenItHasNoBundle() {
    // Minecraft's java and Wine games live outside any .app: the bundle path never matches them.
    let groups = TargetSelector.groups([
        proc(10, "/Users/me/Library/Application Support/minecraft/runtime/jre.bundle/Contents/Home/bin/java", cpu: 3),
        proc(11, "/Users/me/Library/Application Support/minecraft/runtime/jre.bundle/Contents/Home/bin/jspawnhelper", cpu: 1),
        proc(20, "/opt/homebrew/bin/ffmpeg", cpu: 2),
    ])
    var p = SelectionPolicy()
    #expect(Set(TargetSelector.select(groups, policy: p).map(\.name)) == ["java", "jspawnhelper", "ffmpeg"])
    // pid 1 → launcher 5 → java 10 → helper 11; ffmpeg is unrelated.
    let parents: [Int32: Int32] = [5: 1, 10: 5, 11: 10, 20: 1]
    p.excludedPIDs = TargetSelector.family(of: 10, parents: parents)
    #expect(p.excludedPIDs == [10, 11])
    #expect(TargetSelector.select(groups, policy: p).map(\.name) == ["ffmpeg"])
}

@Test func excludedPIDCoversItsWholeGroup() {
    // A Windows game under CrossOver: the game and wineserver share CrossOver's group.
    let groups = TargetSelector.groups([
        proc(30, "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-unix/wine64-preloader", cpu: 3),
        proc(31, "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wineserver", cpu: 1),
    ])
    var p = SelectionPolicy()
    p.excludedPIDs = [30]
    #expect(TargetSelector.select(groups, policy: p).isEmpty)
}

@Test func familyIgnoresCyclesAndUnknownRoots() {
    #expect(TargetSelector.family(of: 7, parents: [:]) == [7])
    #expect(TargetSelector.family(of: 1, parents: [1: 1, 2: 3, 3: 2]) == [1]) // launchd is its own parent
}

@Test func gameCompanionsAreExcludedByName() {
    let groups = TargetSelector.groups([
        proc(40, "/Users/me/Library/Application Support/com.isaacmarovitz.Whisky/Libraries/Wine/bin/wineserver", cpu: 1.5),
    ])
    var p = SelectionPolicy()
    #expect(TargetSelector.select(groups, policy: p).count == 1)
    p.exclusions += GameDetection.companions
    #expect(TargetSelector.select(groups, policy: p).isEmpty)
}

@Test func gameCategories() {
    #expect(GameDetection.isGameCategory("public.app-category.games"))
    #expect(GameDetection.isGameCategory("public.app-category.action-games"))
    #expect(GameDetection.isGameCategory("Public.App-Category.Strategy-Games"))
    #expect(!GameDetection.isGameCategory("public.app-category.developer-tools"))
    #expect(!GameDetection.isGameCategory(nil))
}

@Test func fullScreenWindowsCoverADisplay() {
    let screens = [CGRect(x: 0, y: 0, width: 1470, height: 956), CGRect(x: 1470, y: 0, width: 2560, height: 1440)]
    #expect(GameDetection.coversScreen(CGRect(x: 0, y: 0, width: 1470, height: 956), screens: screens))
    #expect(GameDetection.coversScreen(CGRect(x: 1470, y: 0, width: 2560, height: 1440), screens: screens))
    #expect(!GameDetection.coversScreen(CGRect(x: 0, y: 25, width: 1470, height: 900), screens: screens)) // maximised, not full screen
    #expect(!GameDetection.coversScreen(CGRect(x: 100, y: 100, width: 800, height: 600), screens: screens))
}
