import Accelerate
import Foundation

/// Vector helpers for comparing speaker embeddings.
public enum VoicePrintMath {
    /// Cosine similarity in [-1, 1]; 0 when either vector is empty, zero or
    /// the lengths differ.
    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        let dot = vDSP.dot(lhs, rhs)
        let norms = (vDSP.sumOfSquares(lhs) * vDSP.sumOfSquares(rhs)).squareRoot()
        guard norms > 0 else { return 0 }
        return Double(dot / norms)
    }

    /// `vector` scaled to unit length, or unchanged when its length is zero.
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = vDSP.sumOfSquares(vector).squareRoot()
        guard norm > 0 else { return vector }
        return vDSP.divide(vector, norm)
    }
}
