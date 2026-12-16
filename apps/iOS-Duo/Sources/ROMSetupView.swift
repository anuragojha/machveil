import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Low-text neon ROM onboarding card for MachVeil Duo.
struct ROMSetupView: View {
    var session: DuoGameSessionController
    @State private var isPresentingPicker = false

    private let cyanAccent = Color(red: 0.00, green: 0.94, blue: 1.00)
    private let magentaAccent = Color(red: 0.95, green: 0.25, blue: 0.90)

    var body: some View {
        ZStack {
            ROMCyberGridBackdrop(primary: cyanAccent, secondary: magentaAccent)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(cyanAccent.opacity(0.12))
                            .frame(width: 76, height: 76)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: [cyanAccent, magentaAccent],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 1.8
                                    )
                            )

                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [cyanAccent, .white],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                    .accessibilityHidden(true)

                    Text("MACHVEIL DUO")
                        .font(.system(.title3, design: .monospaced, weight: .black))
                        .tracking(1.6)
                        .foregroundStyle(.white)

                    Text("BYO 64-BIT ROM • USA Z64")
                        .font(.system(.caption, design: .monospaced, weight: .semibold))
                        .foregroundStyle(cyanAccent.opacity(0.85))
                }

                Button {
                    guard !session.isImportingROM else { return }
                    isPresentingPicker = true
                } label: {
                    HStack(spacing: 10) {
                        if session.isImportingROM {
                            ProgressView()
                                .tint(.black)
                            Text("VERIFYING")
                                .font(.system(.callout, design: .monospaced, weight: .black))
                                .tracking(1.0)
                        } else {
                            Image(systemName: "square.and.arrow.down.fill")
                                .font(.body.weight(.bold))
                            Text("IMPORT ROM")
                                .font(.system(.callout, design: .monospaced, weight: .black))
                                .tracking(1.0)
                        }
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: 240, minHeight: 48)
                    .padding(.horizontal, 16)
                    .background(
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [cyanAccent, Color(red: 0.35, green: 0.98, blue: 1.0)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                    )
                    .opacity(session.isImportingROM ? 0.75 : 1.0)
                    .shadow(color: cyanAccent.opacity(0.45), radius: 14, y: 4)
                }
                .buttonStyle(.plain)
                .disabled(session.isImportingROM)
                .accessibilityLabel(session.isImportingROM ? "Verifying user-supplied ROM" : "Import user-supplied USA ROM")
                .accessibilityHint("Opens Files picker to select a .z64, .n64, .v64, or .zip ROM image")

                HStack(spacing: 8) {
                    formatTag(".Z64")
                    formatTag(".N64")
                    formatTag(".V64")
                    formatTag(".ZIP")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Supported formats: Z64, N64, V64, ZIP")

                if let errorText = session.romValidationError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.orange)
                        Text(errorText)
                            .font(.system(.caption, design: .monospaced, weight: .medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.red.opacity(0.18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.orange.opacity(0.65), lineWidth: 1)
                            )
                    )
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(28)
            .frame(maxWidth: 344)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(red: 0.03, green: 0.05, blue: 0.09).opacity(0.92))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [cyanAccent.opacity(0.75), magentaAccent.opacity(0.45)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.5
                            )
                    )
            )
            .shadow(color: .black.opacity(0.65), radius: 28, y: 12)
            .padding(.horizontal, 20)
        }
        .sheet(isPresented: $isPresentingPicker) {
            ROMDocumentPickerRepresentable { pickedURL in
                session.importROM(from: pickedURL)
            }
            .ignoresSafeArea()
        }
    }

    private func formatTag(_ label: String) -> some View {
        Text(label)
            .font(.system(.caption2, design: .monospaced, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.72))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.07))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    )
            )
    }
}

/// Native `UIDocumentPickerViewController` wrapper scoped strictly to N64 ROMs and `.zip` archives.
private struct ROMDocumentPickerRepresentable: UIViewControllerRepresentable {
    var onPickURL: (URL) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPickURL: (URL) -> Void

        init(onPickURL: @escaping (URL) -> Void) {
            self.onPickURL = onPickURL
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let first = urls.first else { return }
            onPickURL(first)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPickURL: onPickURL)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var contentTypes: [UTType] = []
        if let romType = UTType("com.machveil.n64-rom") {
            contentTypes.append(romType)
        } else {
            for ext in ["z64", "n64", "v64"] {
                if let t = UTType(filenameExtension: ext) {
                    contentTypes.append(t)
                }
            }
        }
        contentTypes.append(.zip)

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPickURL = onPickURL
    }
}

/// Vector perspective horizon grid backdrop evoking supersonic neon tracks.
private struct ROMCyberGridBackdrop: View {
    var primary: Color
    var secondary: Color

    var body: some View {
        Canvas { context, size in
            let fullRect = CGRect(origin: .zero, size: size)
            context.fill(
                Path(fullRect),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.01, green: 0.02, blue: 0.05),
                        Color(red: 0.03, green: 0.04, blue: 0.10),
                        Color(red: 0.01, green: 0.02, blue: 0.04)
                    ]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )

            let horizonY = size.height * 0.56
            let vanish = CGPoint(x: size.width * 0.5, y: horizonY)

            for offset in stride(from: -1.6, through: 1.6, by: 0.2) {
                var ray = Path()
                ray.move(to: vanish)
                ray.addLine(to: CGPoint(x: size.width * (0.5 + offset), y: size.height))
                context.stroke(ray, with: .color(primary.opacity(0.14)), lineWidth: 1)
            }

            for idx in 0..<9 {
                let t = pow(Double(idx) / 8.0, 1.8)
                let y = horizonY + (size.height - horizonY) * t
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    line,
                    with: .color((idx == 0 ? secondary : primary).opacity(idx == 0 ? 0.35 : 0.12)),
                    lineWidth: idx == 0 ? 1.4 : 0.9
                )
            }
        }
    }
}
