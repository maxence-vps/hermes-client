import Foundation

/// Defines operations for listing available model aliases and grouped provider model options.
public protocol ModelListing: Sendable {
    /// Lists the model IDs from `GET /models` (or `/v1/models`).
    func listModels() async throws -> ModelListResult

    /// Lists the provider catalog from `GET /models/options?include_unconfigured=false` (or `/api/model/options`).
    func listModelOptions() async throws -> ModelOptionsResult
}

extension HermesClient: ModelListing {}
