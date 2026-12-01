// LinearDocRef.swift — a Linear document reference as the Planner and QA store it (`{slug,url}`): the spec, testing plan
// and QA report widgets' tabs. One module now, so one copy (each in-process widget had its own).

import Foundation
import Work42PluginKit

/// `linear/issues/<KEY>/spec_doc`, `…/testing_doc`, a `qa/docs` entry — a Linear document reference.
struct LinearDocRef: Equatable, Sendable {
    var slug: String
    var url: URL

    init?(_ value: WidgetJSONValue?) {
        guard case .object(let o)? = value,
              case .string(let raw)? = o["url"], let url = URL(string: raw)
        else { return nil }
        self.url = url
        if case .string(let slug)? = o["slug"] { self.slug = slug } else { self.slug = "" }
    }
}
