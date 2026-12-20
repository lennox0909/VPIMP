import Foundation

class ByteReader {
  private let data: Data
  private(set) var offset: Data.Index

  var availableBytes: Int {
    return data.count - offset
  }

  init(_ data: Data) {
    self.data = data
    offset = data.startIndex
  }

  func read<T>() -> T {
    let size = MemoryLayout<T>.size
    let safeOffset = max(data.startIndex, min(offset, data.endIndex))
    if safeOffset + size <= data.endIndex {
      let value = data[safeOffset..<(safeOffset + size)].to(type: T.self)
      offset = safeOffset + size
      return value
    } else {
      var padded = Data(count: size)
      let avail = max(0, data.endIndex - safeOffset)
      if avail > 0 {
        padded.replaceSubrange(0..<avail, with: data[safeOffset..<data.endIndex])
      }
      offset = data.endIndex
      return padded.to(type: T.self)
    }
  }

  func read(count: Int) -> Data {
    guard count > 0 else { return Data() }
    let safeOffset = max(data.startIndex, min(offset, data.endIndex))
    if safeOffset + count <= data.endIndex {
      let value = data[safeOffset..<(safeOffset + count)]
      offset = safeOffset + count
      return Data(value)
    } else {
      var padded = Data(count: count)
      let avail = max(0, data.endIndex - safeOffset)
      if avail > 0 {
        padded.replaceSubrange(0..<avail, with: data[safeOffset..<data.endIndex])
      }
      offset = data.endIndex
      return padded
    }
  }

  func read(from: Int, count: Int) -> Data {
    seek(to: from)
    return read(count: count)
  }

  func seek(to: Int) {
    offset = max(data.startIndex, min(data.startIndex + to, data.endIndex))
  }

  func remaining() -> Data {
    let safeOffset = max(data.startIndex, min(offset, data.endIndex))
    guard safeOffset < data.endIndex else { return Data() }
    return Data(data[safeOffset...])
  }
}

extension ByteReader {
  func read() -> Bool {
    let value: UInt8 = read()
    return value == 1
  }

  func read() -> UUID {
    read(count: 16).to(type: UUID.self)
  }
}
