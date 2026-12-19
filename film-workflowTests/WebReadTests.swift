import Foundation
import Testing

@testable import film_workflow

@Suite("web_read")
@MainActor
struct WebReadTests {
    @Test("Only public http and https addresses are accepted")
    func addressFiltering() {
        #expect(MCPWebHandlers.validated("https://acme.com") != nil)
        #expect(MCPWebHandlers.validated("http://acme.com/about") != nil)

        // A tool the model can point anywhere must not reach the machine it
        // runs on, or the link-local metadata address.
        #expect(MCPWebHandlers.validated("http://localhost:3000") == nil)
        #expect(MCPWebHandlers.validated("http://127.0.0.1/") == nil)
        #expect(MCPWebHandlers.validated("http://192.168.1.5/admin") == nil)
        #expect(MCPWebHandlers.validated("http://169.254.169.254/latest/meta-data") == nil)
        #expect(MCPWebHandlers.validated("http://10.0.0.1") == nil)
        #expect(MCPWebHandlers.validated("http://172.20.0.1") == nil)
        #expect(MCPWebHandlers.validated("file:///etc/passwd") == nil)
        #expect(MCPWebHandlers.validated("not a url") == nil)
    }

    @Test("Ordinary public hostnames are not mistaken for private addresses")
    func hostnamesAreNotAddresses() {
        // Text matching would refuse these: "fd" reads as unique-local IPv6,
        // and the leading labels of the third read as RFC1918.
        for host in ["https://fda.gov", "https://fdic.gov", "https://fd.nl",
                     "https://192.168.1.1.example.com", "https://10.example.com"] {
            #expect(MCPWebHandlers.validated(host) != nil, "\(host) was refused")
        }
    }

    @Test("Address literals are recognised in their short and packed forms")
    func addressShorthands() {
        // `127.1` and `2130706433` both reach the loopback interface.
        #expect(MCPWebHandlers.isPrivateAddress("127.1"))
        #expect(MCPWebHandlers.isPrivateAddress("2130706433"))
        #expect(MCPWebHandlers.isPrivateAddress("::1"))
        #expect(MCPWebHandlers.isPrivateAddress("fc00::1"))
        #expect(MCPWebHandlers.isPrivateAddress("fe80::1"))
        #expect(MCPWebHandlers.isPrivateAddress("100.64.0.1"))
        #expect(MCPWebHandlers.isPrivateAddress("::ffff:127.0.0.1"))

        #expect(!MCPWebHandlers.isPrivateAddress("8.8.8.8"))
        #expect(!MCPWebHandlers.isPrivateAddress("acme.com"))
        #expect(!MCPWebHandlers.isPrivateAddress("2001:4860:4860::8888"))
    }

    @Test("A redirect onto a private host is refused, not followed")
    func redirectsAreRechecked() {
        // The guard runs on the same check as the original URL, off the main
        // actor. A public page redirecting to the metadata address must fail.
        #expect(MCPWebHandlers.validatedNonisolated("https://acme.com") != nil)
        #expect(MCPWebHandlers.validatedNonisolated("http://169.254.169.254/") == nil)
        #expect(MCPWebHandlers.validatedNonisolated("http://localhost/") == nil)
    }

    @Test("A page becomes title, description, text and images")
    func parsesPage() throws {
        let html = """
        <html><head>
          <title>Acme &amp; Co</title>
          <meta name="description" content="We make boots.">
          <meta property="og:image" content="/img/hero.jpg">
        </head><body>
          <script>var tracking = 1;</script>
          <style>body { color: red }</style>
          <h1>Built to last</h1>
          <p>Boots for people who walk.</p>
          <img src="https://cdn.acme.com/boot.png">
          <img src="/img/pixel.gif">
        </body></html>
        """
        let page = MCPWebHandlers.parse(html: html, base: URL(string: "https://acme.com")!)

        #expect(page.title == "Acme & Co")
        #expect(page.description == "We make boots.")
        #expect(page.text.contains("Built to last"))
        #expect(page.text.contains("Boots for people who walk."))
        // Script and style content is not page text.
        #expect(!page.text.contains("tracking"))
        #expect(!page.text.contains("color: red"))

        // Relative images become absolute; tracking pixels are dropped.
        #expect(page.images.contains("https://acme.com/img/hero.jpg"))
        #expect(page.images.contains("https://cdn.acme.com/boot.png"))
        #expect(!page.images.contains { $0.contains("pixel") })
    }
}
