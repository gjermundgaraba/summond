import CoreGraphics
import Foundation

/// Public window-server queries shared by the runtime and workspace backends.
enum WindowServer {
  /// The process's normal-level windows on every Space, front to back.
  static func windows(ofProcess processID: pid_t) -> [AppWindow] {
    // .optionAll includes windows on other spaces (they are simply off-screen);
    // layer 0 filters out status items, overlays, and other non-standard windows.
    let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
    else {
      return []
    }

    return windowList.compactMap { standardWindow(in: $0, processID: processID) }
  }

  /// Current bounds of one window in global top-left coordinates.
  static func frame(ofWindow windowID: CGWindowID) -> CGRect? {
    let windowIDs = [NSNumber(value: windowID)] as CFArray
    guard
      let descriptions = CGWindowListCreateDescriptionFromArray(windowIDs) as? [[String: Any]],
      let boundsDictionary = descriptions.first?[kCGWindowBounds as String] as? NSDictionary
    else {
      return nil
    }

    return CGRect(dictionaryRepresentation: boundsDictionary)
  }

  private static func standardWindow(in window: [String: Any], processID: pid_t) -> AppWindow? {
    guard
      let ownerPID = window[kCGWindowOwnerPID as String] as? NSNumber,
      ownerPID.int32Value == processID,
      let layer = window[kCGWindowLayer as String] as? NSNumber,
      layer.intValue == 0,
      let number = window[kCGWindowNumber as String] as? NSNumber,
      let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
      let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
      !bounds.isEmpty
    else {
      return nil
    }

    let isOnScreen = (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
    return AppWindow(id: CGWindowID(number.uint32Value), frame: bounds, isOnScreen: isOnScreen)
  }
}
