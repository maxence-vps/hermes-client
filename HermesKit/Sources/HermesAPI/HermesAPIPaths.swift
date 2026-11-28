/// Paths of the Hermes API. Conversations go through the session endpoints (`/api/sessions`), so that
/// every conversation is one session stored on the instance.
public enum HermesAPIPaths {
    /// Health probe used by "Test connection".
    /// needs-verification: the Hermes gateway source registers `GET /health` and answers without
    /// checking the API key. The real instance has not been checked yet.
    public static let health = "/health"

    /// Session list used by the conversation list, `GET /api/sessions?limit&offset`.
    /// Read from the Hermes gateway source (`api_server.py`); the real instance has not been checked yet.
    public static let sessions = "/api/sessions"

    /// One session, `GET`, `PATCH` (title) or `DELETE /api/sessions/{id}`. The id is appended as a path segment.
    /// Read from the Hermes gateway source (`api_server.py`).
    public static func session(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)"
    }

    /// Messages of one session, `GET /api/sessions/{id}/messages`. The id is appended as a path segment.
    public static func sessionMessages(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)/messages"
    }

    /// Fork of one session, `POST /api/sessions/{id}/fork`. Copies the messages into a new API session
    /// and ends the original. Read from the Hermes gateway source (`api_server.py`).
    public static func sessionFork(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)/fork"
    }

    /// Chat stream of one session, `POST /api/sessions/{id}/chat/stream` (server-sent events).
    public static func sessionChatStream(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)/chat/stream"
    }
}
