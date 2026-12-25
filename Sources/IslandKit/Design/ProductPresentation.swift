import Foundation

/// Product metadata comes from the same source plist used by the builder.
/// Stable protocol compatibility fields are independent from display text.
public enum ProductIdentity {
    private static let metadata: [String:Any] = {
#if ISLAND_TEST
        if let file = ProcessInfo.processInfo.environment["PRODUCT_IDENTITY_PLIST"],
           let data = try? Data(contentsOf:URL(fileURLWithPath:file)),
           let value = try? PropertyListSerialization.propertyList(from:data,options:[],format:nil) as? [String:Any] { return value }
#endif
        guard let info = Bundle.main.infoDictionary,
              info["CFBundleIdentifier"] as? String == "local.fangxu.publicbeta",
              info["CFBundleExecutable"] as? String == "FangxuPublic" else {
            preconditionFailure("公开测试版产品身份无效")
        }
        return info
    }()
    private static func required(_ key: String) -> String {
        guard let value = metadata[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            preconditionFailure("产品身份配置缺少 \(key)")
        }
        return value
    }

    public static let displayName: String = {
        if let value = metadata["CFBundleDisplayName"] as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        return required("CFBundleName")
    }()
    public static let executableName = required("CFBundleExecutable")
    public static let bundleIdentifier = required("CFBundleIdentifier")
    public static let installedBundlePath = "/Applications/\(displayName).app"
    public static let installedExecutablePath = installedBundlePath + "/Contents/MacOS/" + executableName
    public static let applicationSupportDirectoryName = executableName
    public static let launchAgentLabel = bundleIdentifier + ".launcher"
    public static let integrationPluginID = required("ProductIntegrationPluginID")
}

/// Public-facing text only. Rebranding does not derive storage/protocol
/// identities from this helper.
public enum ProductPresentation {
    public static func resolveDisplayName(displayName: String?, bundleName: String?,
                                           fallback: String = ProductIdentity.displayName) -> String {
        for value in [displayName, bundleName] {
            if let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return fallback
    }

    public static let displayName = ProductIdentity.displayName
}
