//
//  ProgressTrackingDelegate.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/27/25.
//

import Foundation

class ProgressTrackingDelegate: NSObject, URLSessionTaskDelegate {
    let progress: Progress
    let totalBytes: Int64

    init(progress: Progress, totalBytes: Int64) {
        self.progress = progress
        self.totalBytes = totalBytes
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let progressFraction = Double(totalBytesSent) / Double(totalBytes)
        progress.completedUnitCount = Int64(progressFraction * 100)
    }

    /// Required so uploads to the loopback RC over HTTPS aren't rejected
    /// by ATS — sessions configured with this delegate hit our self-signed
    /// cert and need the pin check to pass.
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if !CertificateTrustHelper.handleServerTrustChallenge(challenge, completionHandler: completionHandler) {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
