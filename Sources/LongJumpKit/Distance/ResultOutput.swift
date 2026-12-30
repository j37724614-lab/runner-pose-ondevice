import Foundation

/// The public result (result_output.py).  What the review video and the check images are drawn from is
/// not ported: Server draws them from its own analysis.
public enum ResultOutput {

    /// result_output.public_result: the result without internal `_` keys (also inside `failure`).
    public static func publicResult(_ result: JSONObject) -> JSONObject {
        var clean = JSONObject()
        for (key, value) in result where !key.hasPrefix("_") { clean[key] = value }
        if case .object(let failure)? = clean["failure"] {
            var filtered = JSONObject()
            for (key, value) in failure where !key.hasPrefix("_") { filtered[key] = value }
            clean["failure"] = .object(filtered)
        }
        return clean
    }
}
