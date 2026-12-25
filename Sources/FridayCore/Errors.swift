import Foundation

package struct CLIError: Error, CustomStringConvertible, LocalizedError, Sendable {
  package let description: String
  package let exitCode: Int32

  package init(_ description: String, code: Int32 = 1) {
    self.description = description
    self.exitCode = code
  }

  package var errorDescription: String? { description }
}
