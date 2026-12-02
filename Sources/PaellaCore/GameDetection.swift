import CoreGraphics
import Foundation

/// Pure rules for game mode: is the frontmost app a game? The AppKit side gathers the inputs.
public enum GameDetection {
    /// Processes a running game may block on. Pausing them stalls the game even though the game itself
    /// runs free (Wine's server process synchronises every Windows game under CrossOver or Whisky; the
    /// Steam client serves the overlay and input). While a game is frontmost they are never limited.
    public static let companions = ["wineserver", "Steam", "steam_osx", "steamwebhelper"]

    /// `LSApplicationCategoryType` of a game: `public.app-category.games` or one of its subcategories
    /// (`public.app-category.action-games`, `…strategy-games`, …).
    public static func isGameCategory(_ category: String?) -> Bool {
        guard let c = category?.lowercased(), c.hasPrefix("public.app-category.") else { return false }
        return c.hasSuffix("games")
    }

    /// True if a window covers a whole screen: a full-screen game, or one in a borderless window the
    /// size of the display (common for ports and Wine). A 1-point tolerance absorbs rounding.
    public static func coversScreen(_ window: CGRect, screens: [CGRect]) -> Bool {
        screens.contains { s in
            s.width > 0 && window.width >= s.width - 1 && window.height >= s.height - 1
                && abs(window.minX - s.minX) <= 1 && abs(window.minY - s.minY) <= 1
        }
    }
}
