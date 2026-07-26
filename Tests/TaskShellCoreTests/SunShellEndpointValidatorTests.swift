import Foundation
import Testing
@testable import TaskShellCore

@Test func endpointValidatorAcceptsHTTPS() throws {
    let url = try SunShellEndpointValidator.validatedBaseURL("https://api.example.com/v1")
    #expect(url.absoluteString == "https://api.example.com/v1")
}

@Test func endpointValidatorAcceptsLoopbackHTTP() throws {
    for host in ["127.0.0.1", "localhost", "127.0.0.42"] {
        _ = try SunShellEndpointValidator.validatedBaseURL("http://\(host):11434/v1")
    }
    // IPv6 loopback requires bracket syntax in a URL.
    _ = try SunShellEndpointValidator.validatedBaseURL("http://[::1]:11434/v1")
}

@Test func endpointValidatorRejectsNonLoopbackHTTP() {
    #expect(throws: SunShellEndpointValidationError.insecureBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("http://example.com/v1")
    }
}

@Test func endpointValidatorRejectsMissingSchemeOrHost() {
    #expect(throws: SunShellEndpointValidationError.invalidBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("not a url")
    }
    #expect(throws: SunShellEndpointValidationError.invalidBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("https:///v1")
    }
}

@Test func endpointValidatorRejectsEmbeddedCredentials() {
    #expect(throws: SunShellEndpointValidationError.invalidBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("https://user:pass@example.com/v1")
    }
}

@Test func endpointValidatorRejectsQueryAndFragment() {
    #expect(throws: SunShellEndpointValidationError.invalidBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("https://example.com/v1?key=1")
    }
    #expect(throws: SunShellEndpointValidationError.invalidBaseURL) {
        try SunShellEndpointValidator.validatedBaseURL("https://example.com/v1#frag")
    }
}

@Test func endpointValidatorStripsTrailingSlashes() throws {
    let url = try SunShellEndpointValidator.validatedBaseURL("https://example.com/v1///")
    #expect(url.absoluteString == "https://example.com/v1")
}

@Test func endpointValidatorIsIdempotent() throws {
    let once = try SunShellEndpointValidator.validatedBaseURL("https://example.com/v1/")
    let twice = try SunShellEndpointValidator.validatedBaseURL(once.absoluteString)
    #expect(once == twice)
}
