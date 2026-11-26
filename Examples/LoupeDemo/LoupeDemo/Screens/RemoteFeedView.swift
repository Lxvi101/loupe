// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import SwiftUI

struct RemoteItem: Decodable, Identifiable {
    let id: Int
    let title: String
}

/// A screen that loads JSON with URLSession.shared and an image with
/// AsyncImage. loupe serves both from Loupe/Network (`network: replay`);
/// `--network record` fetches and saves them.
struct RemoteFeedView: View {
    let baseURL: URL
    @State private var items: [RemoteItem] = []
    @State private var error: String?

    var body: some View {
        List {
            AsyncImage(url: baseURL.appendingPathComponent("hero.png")) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFit().accessibilityLabel("Hero image")
                case .failure: Text("Image failed to load")
                default: ProgressView()
                }
            }
            .frame(height: 120)
            if let error { Text("Couldn't load items: \(error)") }
            ForEach(items) { Text($0.title) }
        }
        .navigationTitle("Remote")
        .task {
            do {
                let (data, _) = try await URLSession.shared.data(from: baseURL.appendingPathComponent("items.json"))
                items = try JSONDecoder().decode([RemoteItem].self, from: data)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
