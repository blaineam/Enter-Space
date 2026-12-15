//
//  BoolOptionView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//


import SwiftUI

struct BoolOptionView: View {
    let option: ProviderOptions
    @Binding var params: [String: Any]
    @State private var isOn: Bool
    
    init(option: ProviderOptions, params: Binding<[String: Any]>) {
        self.option = option
        self._params = params
        self._isOn = State(initialValue: params.wrappedValue[option.name] as? Bool ?? (option.defaultStr == "true"))
    }
    
    var body: some View {
        HStack {
            Text(option.name)
            Spacer()
            Toggle("", isOn: $isOn).menuActionDismissBehavior(.automatic)
                .onChange(of: isOn) { oldValue, newValue in
                    params[option.name] = newValue
                }
        }
        .contextMenu {
            Button(action: {
                let message = buildHelpMessage(for: option)
                alertMessage = message
                showingAlert = true
            }) {
                Text("Show Help")
                Image(systemName: "info.circle")
            }.menuActionDismissBehavior(.automatic)
        }
    }
    
    @State private var showingAlert = false
    @State private var alertMessage = ""
    
    private func buildHelpMessage(for option: ProviderOptions) -> String {
        var message = option.help
        if let examples = option.examples, !examples.isEmpty {
            message += "\nExamples: "
            message += examples.map { "\($0.value ?? "") (\($0.help ?? "No description"))" }.joined(separator: "\n")
        }
        return message
    }
}
