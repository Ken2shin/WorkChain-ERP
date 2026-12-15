import Foundation
import Crypto
import CryptoKit

enum SessionError: Error {
    case invalidToken
    case sessionExpired
    case sessionRevoked
    case invalidTenant
    case insufficientPermissions
    case tokenGenerationFailed
    case serverMisconfiguration
}

enum SessionState: String, Codable {
    case active = "ACTIVE"
    case suspended = "SUSPENDED"
    case revoked = "REVOKED"
    case expired = "EXPIRED"
}

struct SessionToken: Codable {
    let token: String
    let expiresAt: Date
    let refreshToken: String
    let scope: [String]
    let tenantId: String // tied to this tenant
}

struct Session: Codable, Identifiable {
    let id: String
    let userId: String
    let tenantId: String
    let token: String
    let refreshToken: String
    var state: SessionState
    let createdAt: Date
    let expiresAt: Date
    var lastActivityAt: Date
    let ipAddress: String
    let userAgent: String
    let deviceId: String
    let scope: [String]
    
    var riskScore: Double
    var isCompromised: Bool
}

class TokenGenerator {
    private let encoder = JSONEncoder()
    
    func generateToken(length: Int = 32) throws -> String {
        var randomBytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, length, &randomBytes)
        
        guard status == errSecSuccess else {
            throw SessionError.tokenGenerationFailed
        }
        return Data(randomBytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    
    func generateJWT(userId: String, tenantId: String, expiresIn: TimeInterval) throws -> String {
        // no secret in env: fail here instead of signing with an empty key
        guard let secretKey = ProcessInfo.processInfo.environment["JWT_SECRET"], !secretKey.isEmpty else {
            print("CRITICAL: JWT_SECRET environment variable is missing.")
            throw SessionError.serverMisconfiguration
        }
        
        let header = ["alg": "HS256", "typ": "JWT"]
        let payload: [String: Any] = [
            "sub": userId,
            "tenant_id": tenantId, // tenant claim
            "iat": Int(Date().timeIntervalSince1970),
            "exp": Int(Date().timeIntervalSince1970 + expiresIn),
            "iss": "workchain-erp"
        ]
        
        let headerData = try JSONSerialization.data(withJSONObject: header)
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        
        func base64Url(_ data: Data) -> String {
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        
        let headerB64 = base64Url(headerData)
        let payloadB64 = base64Url(payloadData)
        let message = "\(headerB64).\(payloadB64)"
        
        let key = SymmetricKey(data: secretKey.data(using: .utf8)!)
        let signature = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        let signatureB64 = base64Url(Data(signature))
        
        return "\(message).\(signatureB64)"
    }
}

actor SecureSessionStore {
    private var sessions: [String: Session] = [:]
    
    // secondary index, so listing a user's sessions doesn't need a full scan
    private var userSessionsIndex: [String: Set<String>] = [:]
    
    private let tokenGenerator = TokenGenerator()
    
    init() {}
    
    func createSession(
        userId: String,
        tenantId: String,
        ipAddress: String,
        userAgent: String,
        deviceId: String,
        permissions: [String]
    ) throws -> Session {
        let sessionId = UUID().uuidString
        let token = try tokenGenerator.generateToken()
        let refreshToken = try tokenGenerator.generateToken()
        let expiresAt = Date().addingTimeInterval(3600) // 1 hour
        
        let session = Session(
            id: sessionId,
            userId: userId,
            tenantId: tenantId,
            token: token,
            refreshToken: refreshToken,
            state: .active,
            createdAt: Date(),
            expiresAt: expiresAt,
            lastActivityAt: Date(),
            ipAddress: ipAddress,
            userAgent: userAgent,
            deviceId: deviceId,
            scope: permissions,
            riskScore: 0.0,
            isCompromised: false
        )
        
        sessions[sessionId] = session
        
        if userSessionsIndex[userId] == nil {
            userSessionsIndex[userId] = []
        }
        userSessionsIndex[userId]?.insert(sessionId)
        
        return session
    }
    
    func validateAndGetSession(sessionId: String, expectedTenantId: String) throws -> Session {
        guard let session = sessions[sessionId] else {
            throw SessionError.invalidToken
        }
        
        // a session from another tenant must be rejected even if the id matches
        guard session.tenantId == expectedTenantId else {
            print("SECURITY ALERT: Cross-tenant access attempt. Session Tenant: \(session.tenantId), Req Tenant: \(expectedTenantId)")
            throw SessionError.invalidTenant
        }
        
        guard session.state == .active else { throw SessionError.sessionRevoked }
        guard session.expiresAt > Date() else { throw SessionError.sessionExpired }
        
        return session
    }
    
    func touchSession(_ sessionId: String) {
        if var session = sessions[sessionId] {
            session.lastActivityAt = Date()
            sessions[sessionId] = session
        }
    }
    
    func revokeSession(_ sessionId: String) {
        if var session = sessions[sessionId] {
            session.state = .revoked
            sessions[sessionId] = session
            // left in the user index until cleanup runs
        }
    }
    
    func cleanupExpiredSessions() {
        let now = Date()
        var expiredIds: [String] = []
        
        for (id, session) in sessions {
            if session.expiresAt < now || session.state == .revoked {
                expiredIds.append(id)
            }
        }
        
        for id in expiredIds {
            if let userId = sessions[id]?.userId {
                userSessionsIndex[userId]?.remove(id)
            }
            sessions.removeValue(forKey: id)
        }
        
        if !expiredIds.isEmpty {
            print("Cleanup: Removed \(expiredIds.count) expired sessions.")
        }
    }
    
    func getActiveSessions(userId: String, tenantId: String) -> [Session] {
        guard let sessionIds = userSessionsIndex[userId] else { return [] }
        
        return sessionIds.compactMap { id in
            guard let session = sessions[id],
                  session.tenantId == tenantId,
                  session.state == .active,
                  session.expiresAt > Date() else {
                return nil
            }
            return session
        }
    }
    
    func markCompromised(userId: String, tenantId: String) {
        let active = getActiveSessions(userId: userId, tenantId: tenantId)
        for session in active {
            var updated = session
            updated.isCompromised = true
            updated.state = .revoked
            sessions[session.id] = updated
        }
    }
}

actor SessionManager {
    private let store: SecureSessionStore
    private var cleanupTask: Task<Void, Never>?
    
    init() {
        self.store = SecureSessionStore()
        startCleanupLoop()
    }
    
    deinit {
        cleanupTask?.cancel()
    }
    
    func login(
        userId: String,
        tenantId: String,
        ipAddress: String,
        userAgent: String,
        deviceId: String,
        permissions: [String]
    ) async throws -> SessionToken {
        
        let session = try await store.createSession(
            userId: userId,
            tenantId: tenantId,
            ipAddress: ipAddress,
            userAgent: userAgent,
            deviceId: deviceId,
            permissions: permissions
        )
        
        return SessionToken(
            token: session.token,
            expiresAt: session.expiresAt,
            refreshToken: session.refreshToken,
            scope: session.scope,
            tenantId: session.tenantId
        )
    }
    
    func verifyRequest(token: String, tenantId: String) async throws -> Session {
        // opaque tokens: the token itself is used as the session id
        
        let session = try await store.validateAndGetSession(sessionId: token, expectedTenantId: tenantId)
        
        await store.touchSession(token)
        
        return session
    }
    
    func logout(sessionId: String) async {
        await store.revokeSession(sessionId)
    }
    
    private func startCleanupLoop() {
        cleanupTask = Task {
            while !Task.isCancelled {
                // 1 hour, in nanoseconds
                try? await Task.sleep(nanoseconds: 3600 * 1_000_000_000)
                await store.cleanupExpiredSessions()
            }
        }
    }
}