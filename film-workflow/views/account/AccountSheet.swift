import RxAuthSwift
import SwiftUI

struct AccountSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AccountDetailContent()
                .navigationTitle("Account")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 580)
        #endif
    }
}

struct AccountDetailContent: View {
    let auth: AuthManager
    let usage: FlowcyUsageStore
    @State private var navigation = AppNavigation.shared
    @State private var confirmSignOut = false

    init(auth: AuthManager = .shared, usage: FlowcyUsageStore = .shared) {
        self.auth = auth
        self.usage = usage
    }

    var body: some View {
        Group {
            if auth.isAuthenticated {
                Form {
                    Section {
                        if let meters = usage.meters {
                            if meters.isEmpty {
                                Text("No usage meters are configured for this account.")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(meters) { meter in
                                FlowcyUsageMeterRow(meter: meter)
                            }
                        } else if usage.error == nil {
                            ProgressView("Loading usage…")
                                .controlSize(.small)
                        }
                        if let error = usage.error {
                            Label("Couldn’t refresh Flowcy usage.", systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Text("Flowcy usage")
                            Spacer()
                            Button {
                                Task { await usage.refresh() }
                            } label: {
                                Label("Refresh usage", systemImage: "arrow.clockwise")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .disabled(usage.isLoading)
                            .help("Refresh usage")
                        }
                    } footer: {
                        Text("Usage includes pending reservations.")
                            .font(.caption)
                    }

                    Section {
                        Link("Manage Flowcy billing", destination: BackendConfig.flowcyBillingURL)
                    }

                    Section("Signed in as") {
                        HStack {
                            Text(auth.currentUser?.email ?? auth.currentUser?.name ?? String(localized: "RxLab account"))
                                .lineLimit(1)
                            Spacer()
                            Button("Sign Out") { confirmSignOut = true }
                        }
                    }
                }
                .formStyle(.grouped)
                .task(id: auth.currentUser?.id) { await usage.refresh() }
            } else if auth.isRestoring {
                AccountRestorationView(auth: auth)
            } else {
                ContentUnavailableView {
                    Label("Account Not Signed In", systemImage: "person.crop.circle.badge.xmark")
                } description: {
                    Text("Sign in to your RxLab account to see your Flowcy usage and billing.")
                } actions: {
                    Button("Sign In…") { navigation.requestSignIn() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .alert("Sign out?", isPresented: $confirmSignOut) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) { Task { await auth.signOut() } }
        } message: {
            Text("Sign in again to use Flowcy from this device.")
        }
    }
}

struct FlowcyUsageMeterRow: View {
    let meter: FlowcyUsageMeter

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(windowName)
                    .fontWeight(.medium)
                Spacer()
                if let fraction = meter.usedFraction {
                    Text("\(fraction.formatted(.percent.precision(.fractionLength(0...1)))) used")
                } else {
                    Text("Unlimited")
                }
            }
            .monospacedDigit()
            if let fraction = meter.usedFraction {
                ProgressView(value: fraction)
                    .accessibilityHidden(true)
            }
            if let reset = meter.resetsAt {
                Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var windowName: String {
        switch meter.key {
        case "agent_cost_5h": String(localized: "5 hours")
        case "agent_cost_7d": String(localized: "7 days")
        case "agent_cost_30d": String(localized: "30 days")
        default: meter.key
        }
    }
}
