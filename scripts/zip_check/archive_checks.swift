// ZipArchive 畸形输入与回归自检：ZIP64 越界、CRC32/解压上限、失败清理、prune 保护、add 替换语义
import Foundation

/// 断言失败时打印原因并以非零码退出
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

private func putLE(_ data: inout Data, _ value: UInt64, _ bytes: Int) {
    for i in 0..<bytes { data.append(UInt8((value >> UInt64(i * 8)) & 0xFF)) }
}

private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFFFFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc & 1) != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1 }
    }
    return crc ^ 0xFFFFFFFF
}

private func localHeader(name: String, method: UInt16 = 0, flags: UInt16 = 0, crc: UInt32,
                         compressedSize: UInt32, size: UInt32, extra: Data = Data()) -> Data {
    let nameData = Data(name.utf8)
    var d = Data()
    putLE(&d, 0x04034b50, 4)
    putLE(&d, 20, 2)
    putLE(&d, UInt64(flags), 2)
    putLE(&d, UInt64(method), 2)
    putLE(&d, 0, 2)
    putLE(&d, 0, 2)
    putLE(&d, UInt64(crc), 4)
    putLE(&d, UInt64(compressedSize), 4)
    putLE(&d, UInt64(size), 4)
    putLE(&d, UInt64(nameData.count), 2)
    putLE(&d, UInt64(extra.count), 2)
    d.append(nameData)
    d.append(extra)
    return d
}

private func centralRecord(name: String, method: UInt16 = 0, flags: UInt16 = 0, crc: UInt32,
                           compressedSize: UInt32, size: UInt32, localOffset: UInt32,
                           extra: Data = Data(), comment: Data = Data()) -> Data {
    let nameData = Data(name.utf8)
    var d = Data()
    putLE(&d, 0x02014b50, 4)
    putLE(&d, 20, 2)
    putLE(&d, 20, 2)
    putLE(&d, UInt64(flags), 2)
    putLE(&d, UInt64(method), 2)
    putLE(&d, 0, 2)
    putLE(&d, 0, 2)
    putLE(&d, UInt64(crc), 4)
    putLE(&d, UInt64(compressedSize), 4)
    putLE(&d, UInt64(size), 4)
    putLE(&d, UInt64(nameData.count), 2)
    putLE(&d, UInt64(extra.count), 2)
    putLE(&d, UInt64(comment.count), 2)
    putLE(&d, 0, 2)
    putLE(&d, 0, 2)
    putLE(&d, 0, 4)
    putLE(&d, UInt64(localOffset), 4)
    d.append(nameData)
    d.append(extra)
    d.append(comment)
    return d
}

private func eocd(count: UInt16, cdSize: UInt32, cdOffset: UInt32, comment: Data = Data()) -> Data {
    var d = Data()
    putLE(&d, 0x06054b50, 4)
    putLE(&d, 0, 2)
    putLE(&d, 0, 2)
    putLE(&d, UInt64(count), 2)
    putLE(&d, UInt64(count), 2)
    putLE(&d, UInt64(cdSize), 4)
    putLE(&d, UInt64(cdOffset), 4)
    putLE(&d, UInt64(comment.count), 2)
    d.append(comment)
    return d
}

private func zip64RecordAndLocator(count: UInt64, cdSize: UInt64, cdOffset: UInt64,
                                   recordOffset: UInt64) -> (record: Data, locator: Data) {
    var record = Data()
    putLE(&record, 0x06064b50, 4)
    putLE(&record, 44, 8)
    putLE(&record, 45, 2)
    putLE(&record, 45, 2)
    putLE(&record, 0, 4)
    putLE(&record, 0, 4)
    putLE(&record, 0, 8)
    putLE(&record, count, 8)
    putLE(&record, cdSize, 8)
    putLE(&record, cdOffset, 8)
    check(record.count == 56, "zip64 EOCD 记录长度应为 56")

    var locator = Data()
    putLE(&locator, 0x07064b50, 4)
    putLE(&locator, 0, 4)
    putLE(&locator, recordOffset, 8)
    putLE(&locator, 1, 4)
    check(locator.count == 20, "zip64 locator 长度应为 20")
    return (record, locator)
}

private func writeFixture(_ data: Data, to root: URL, name: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

private func makeSingleEntryZip(name: String, method: UInt16, flags: UInt16 = 0,
                                crc: UInt32, compressed: Data, size: UInt32,
                                localSizeOverride: UInt32? = nil) -> Data {
    var file = Data()
    file.append(localHeader(name: name, method: method, flags: flags, crc: crc,
                            compressedSize: UInt32(compressed.count), size: localSizeOverride ?? size))
    file.append(compressed)
    let cdOffset = UInt32(file.count)
    let central = centralRecord(name: name, method: method, flags: flags, crc: crc,
                                compressedSize: UInt32(compressed.count), size: size, localOffset: 0)
    file.append(central)
    file.append(eocd(count: 1, cdSize: UInt32(central.count), cdOffset: cdOffset))
    return file
}

private func rawDeflateStored(_ content: Data) -> Data {
    var d = Data()
    d.append(0x01)  // BFINAL=1, BTYPE=00（存储块），补零到字节边界
    let length = UInt16(content.count)
    putLE(&d, UInt64(length), 2)
    putLE(&d, UInt64(~length & 0xFFFF), 2)
    d.append(content)
    return d
}

private func extractedDirs() -> Set<String> {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BitXplore-zip", isDirectory: true)
    return Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
}

/// 畸形 ZIP64 EOCD/中央目录字段必须抛 malformed，不能触发 Int trap
private func checkMalformedZip64(root: URL) throws {
    let cases: [(String, UInt64, UInt64, UInt64)] = [
        ("neg_offset", 0, 0, 0xFFFFFFFFFFFFFFFF),
        ("high_bit_offset", 0, 0, 0x8000000000000000),
        ("overflow_sum", 0, 16, 0xFFFFFFFFFFFFFFF0),
        ("huge_count", 0xFFFFFFFFFFFFFFFF, 0, 0),
        ("huge_cd_size", 0, 0xFFFFFFFFFFFFFFFF, 0),
    ]
    for (name, count, cdSize, cdOffset) in cases {
        var file = Data()
        let z64 = zip64RecordAndLocator(count: count, cdSize: cdSize, cdOffset: cdOffset,
                                        recordOffset: UInt64(file.count))
        file.append(z64.record)
        file.append(z64.locator)
        file.append(eocd(count: 0xFFFF, cdSize: 0xFFFFFFFF, cdOffset: 0xFFFFFFFF))
        let url = try writeFixture(file, to: root, name: "zip64_\(name).zip")
        do {
            _ = try ZipArchive.entries(of: url)
            check(false, "畸形 ZIP64 \(name) 应抛错")
        } catch {
            check((error as? ZipArchive.ZipError) == .malformed,
                          "畸形 ZIP64 \(name) 应抛 malformed，实际 \(error)")
        }
    }
}

/// ZIP64 extra 字段越界必须拒绝；合法的 ZIP64 extra 仍能正确解析
private func checkZip64ExtraBounds(root: URL) throws {
    // 0x0001 字段只有 2 字节，不够 8 字节的 size
    let shortExtra = Data([0x01, 0x00, 0x02, 0x00, 0xAA, 0xBB])
    let shortCentral = centralRecord(name: "a", crc: 0, compressedSize: 0xFFFFFFFF, size: 0xFFFFFFFF,
                                     localOffset: 0, extra: shortExtra,
                                     comment: Data(repeating: 0xCC, count: 16))
    let shortZip = shortCentral + eocd(count: 1, cdSize: UInt32(shortCentral.count), cdOffset: 0)
    let shortURL = try writeFixture(shortZip, to: root, name: "zip64_extra_short.zip")
    do {
        _ = try ZipArchive.entries(of: shortURL)
        check(false, "ZIP64 extra 长度不足应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "ZIP64 extra 长度不足应抛 malformed")
    }

    // extra 字段声明的 len 超过 extraEnd
    let bogusExtra = Data([0x99, 0x99, 0xFF, 0x0F])
    let bogusCentral = centralRecord(name: "b", crc: 0, compressedSize: 0, size: 0,
                                     localOffset: 0, extra: bogusExtra)
    let bogusZip = bogusCentral + eocd(count: 1, cdSize: UInt32(bogusCentral.count), cdOffset: 0)
    let bogusURL = try writeFixture(bogusZip, to: root, name: "zip64_extra_bogus.zip")
    do {
        _ = try ZipArchive.entries(of: bogusURL)
        check(false, "ZIP64 extra len 越界应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "ZIP64 extra len 越界应抛 malformed")
    }

    // 合法 ZIP64 extra：size/compressedSize/localOffset 都置哨兵并指向 24 字节扩展数据
    let content = Data("hi".utf8)
    let checksum = crc32(content)
    var extra = Data()
    putLE(&extra, 0x0001, 2)
    putLE(&extra, 24, 2)
    putLE(&extra, UInt64(content.count), 8)  // size
    putLE(&extra, UInt64(content.count), 8)  // compressedSize
    putLE(&extra, 0, 8)                      // localHeaderOffset
    let local = localHeader(name: "z64.txt", crc: checksum,
                            compressedSize: UInt32(content.count), size: UInt32(content.count))
    let central = centralRecord(name: "z64.txt", crc: checksum, compressedSize: 0xFFFFFFFF,
                                size: 0xFFFFFFFF, localOffset: 0xFFFFFFFF, extra: extra)
    var file = Data()
    file.append(local)
    file.append(content)
    let cdOffset = UInt32(file.count)
    file.append(central)
    file.append(eocd(count: 1, cdSize: UInt32(central.count), cdOffset: cdOffset))
    let validURL = try writeFixture(file, to: root, name: "zip64_extra_valid.zip")
    let out = try ZipArchive.extract(zip: validURL, inner: "z64.txt")
    check(try Data(contentsOf: out) == content, "合法 ZIP64 extra 解出内容应一致")
}

/// 合法 ZIP64 EOCD（哨兵字段 + zip64 记录）仍能正常解析与解压
private func checkValidZip64(root: URL) throws {
    let content = Data("hello".utf8)
    let checksum = crc32(content)
    let local = localHeader(name: "hello.txt", crc: checksum,
                            compressedSize: UInt32(content.count), size: UInt32(content.count))
    let central = centralRecord(name: "hello.txt", crc: checksum,
                                compressedSize: UInt32(content.count), size: UInt32(content.count),
                                localOffset: 0)
    var file = Data()
    file.append(local)
    file.append(content)
    let cdOffset = UInt32(file.count)
    file.append(central)
    let recordOffset = UInt64(file.count)
    let z64 = zip64RecordAndLocator(count: 1, cdSize: UInt64(central.count), cdOffset: UInt64(cdOffset),
                                    recordOffset: recordOffset)
    file.append(z64.record)
    file.append(z64.locator)
    file.append(eocd(count: 0xFFFF, cdSize: 0xFFFFFFFF, cdOffset: 0xFFFFFFFF))
    let url = try writeFixture(file, to: root, name: "zip64_valid.zip")
    let entries = try ZipArchive.entries(of: url)
    check(entries.count == 1 && entries[0].size == content.count, "合法 ZIP64 EOCD 应解析出 1 条")
    let out = try ZipArchive.extract(zip: url, inner: "hello.txt")
    check(try Data(contentsOf: out) == content, "合法 ZIP64 EOCD 解出内容应一致")
}

/// CRC32 不匹配必须拒绝；deflate 流出超过声明大小时立即失败且不残留临时目录
private func checkCRCAndSizeLimit(root: URL) throws {
    let content = Data("hello".utf8)
    let checksum = crc32(content)

    // stored CRC 错误
    let badStored = makeSingleEntryZip(name: "bad.txt", method: 0, crc: checksum ^ 1,
                                       compressed: content, size: UInt32(content.count))
    let badStoredURL = try writeFixture(badStored, to: root, name: "crc_bad_stored.zip")
    let before = extractedDirs()
    do {
        _ = try ZipArchive.extract(zip: badStoredURL, inner: "bad.txt")
        check(false, "stored CRC 错误应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "stored CRC 错误应抛 malformed")
    }
    check(extractedDirs() == before, "CRC 失败后不应残留临时目录")

    // stored CRC 正确
    let goodStored = makeSingleEntryZip(name: "good.txt", method: 0, crc: checksum,
                                        compressed: content, size: UInt32(content.count))
    let goodStoredURL = try writeFixture(goodStored, to: root, name: "crc_good_stored.zip")
    let goodOut = try ZipArchive.extract(zip: goodStoredURL, inner: "good.txt")
    check(try Data(contentsOf: goodOut) == content, "stored CRC 正确应正常解出")

    // deflate CRC 错误
    let compressed = rawDeflateStored(content)
    let badDeflate = makeSingleEntryZip(name: "bad.txt", method: 8, crc: checksum ^ 1,
                                        compressed: compressed, size: UInt32(content.count))
    let badDeflateURL = try writeFixture(badDeflate, to: root, name: "crc_bad_deflate.zip")
    do {
        _ = try ZipArchive.extract(zip: badDeflateURL, inner: "bad.txt")
        check(false, "deflate CRC 错误应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "deflate CRC 错误应抛 malformed")
    }

    // deflate CRC 正确
    let goodDeflate = makeSingleEntryZip(name: "good.txt", method: 8, crc: checksum,
                                          compressed: compressed, size: UInt32(content.count))
    let goodDeflateURL = try writeFixture(goodDeflate, to: root, name: "crc_good_deflate.zip")
    let deflateOut = try ZipArchive.extract(zip: goodDeflateURL, inner: "good.txt")
    check(try Data(contentsOf: deflateOut) == content, "deflate CRC 正确应正常解出")

    // 声明 size=10 但 deflate 流解出 1024 字节：必须在写盘上限处失败并清理
    let bombContent = Data(repeating: 0x41, count: 1024)
    let bombCompressed = rawDeflateStored(bombContent)
    let bomb = makeSingleEntryZip(name: "bomb.txt", method: 8, crc: crc32(bombContent),
                                  compressed: bombCompressed, size: 10)
    let bombURL = try writeFixture(bomb, to: root, name: "size_bomb.zip")
    let beforeBomb = extractedDirs()
    do {
        _ = try ZipArchive.extract(zip: bombURL, inner: "bomb.txt")
        check(false, "deflate 超出声明 size 应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "deflate 超出声明 size 应抛 malformed")
    }
    check(extractedDirs() == beforeBomb, "解压超限失败后不应残留临时目录")

    // stored 声明 compressedSize 与 size 不一致（无压缩却声称不同大小）应拒绝
    let mismatchLocal = localHeader(name: "m.txt", method: 0, crc: checksum,
                                    compressedSize: 5, size: 100)
    let mismatchCentral = centralRecord(name: "m.txt", crc: checksum, compressedSize: 5, size: 100,
                                        localOffset: 0)
    var mismatch = Data()
    mismatch.append(mismatchLocal)
    mismatch.append(content)
    let mismatchOffset = UInt32(mismatch.count)
    mismatch.append(mismatchCentral)
    mismatch.append(eocd(count: 1, cdSize: UInt32(mismatchCentral.count), cdOffset: mismatchOffset))
    let mismatchURL = try writeFixture(mismatch, to: root, name: "stored_size_mismatch.zip")
    do {
        _ = try ZipArchive.extract(zip: mismatchURL, inner: "m.txt")
        check(false, "stored 大小不一致应抛 malformed")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "stored 大小不一致应抛 malformed")
    }
}

/// 目录解压中途失败（加密条目）后不得残留本次临时目录和半截文件
private func checkExtractFailureCleanup(root: URL) throws {
    let first = Data("ok".utf8)
    let local1 = localHeader(name: "d/a.txt", crc: crc32(first),
                             compressedSize: UInt32(first.count), size: UInt32(first.count))
    let local2 = localHeader(name: "d/b.txt", flags: 1, crc: 0, compressedSize: 3, size: 3)
    let central1 = centralRecord(name: "d/a.txt", crc: crc32(first),
                                 compressedSize: UInt32(first.count), size: UInt32(first.count),
                                 localOffset: 0)
    let offset2 = UInt32(local1.count + first.count)
    let central2 = centralRecord(name: "d/b.txt", flags: 1, crc: 0, compressedSize: 3, size: 3,
                                 localOffset: offset2)
    var file = Data()
    file.append(local1)
    file.append(first)
    file.append(local2)
    file.append(Data("sec".utf8))
    let cdOffset = UInt32(file.count)
    file.append(central1)
    file.append(central2)
    file.append(eocd(count: 2, cdSize: UInt32(central1.count + central2.count), cdOffset: cdOffset))
    let url = try writeFixture(file, to: root, name: "dir_encrypted.zip")

    let before = extractedDirs()
    do {
        _ = try ZipArchive.extract(zip: url, inner: "d")
        check(false, "目录含加密条目应抛 encrypted")
    } catch {
        check((error as? ZipArchive.ZipError) == .encrypted, "目录含加密条目应抛 encrypted")
    }
    check(extractedDirs() == before, "目录解压失败后不应残留临时目录")
}

/// prune 只清理无缓存引用的过期目录，仍被缓存引用的解出结果不能被删
private func checkPruneProtectsCached(root: URL) throws {
    let fm = FileManager.default
    let keepContent = Data("keep".utf8)
    let keepZip = makeSingleEntryZip(name: "keep.txt", method: 0, crc: crc32(keepContent),
                                     compressed: keepContent, size: UInt32(keepContent.count))
    let keepZipURL = try writeFixture(keepZip, to: root, name: "prune_keep.zip")
    let keepURL = try ZipArchive.extract(zip: keepZipURL, inner: "keep.txt")
    let cachedDir = keepURL.deletingLastPathComponent()
    let old = Date(timeIntervalSinceNow: -48 * 3600)
    try fm.setAttributes([.creationDate: old], ofItemAtPath: cachedDir.path)

    let tempZipRoot = fm.temporaryDirectory.appendingPathComponent("BitXplore-zip", isDirectory: true)
    let orphan = tempZipRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
    try fm.setAttributes([.creationDate: old], ofItemAtPath: orphan.path)

    let triggerContent = Data("trigger".utf8)
    let triggerZip = makeSingleEntryZip(name: "trigger.txt", method: 0, crc: crc32(triggerContent),
                                        compressed: triggerContent, size: UInt32(triggerContent.count))
    let triggerZipURL = try writeFixture(triggerZip, to: root, name: "prune_trigger.zip")
    _ = try ZipArchive.extract(zip: triggerZipURL, inner: "trigger.txt")

    check(!fm.fileExists(atPath: orphan.path), "超过 24h 且无引用的临时目录应被 prune")
    check(fm.fileExists(atPath: cachedDir.path), "仍被缓存引用的解出目录不应被 prune")
    check(fm.fileExists(atPath: keepURL.path), "缓存解出的文件不应被 prune 删除")
}

/// add 替换目录时必须清掉旧子项，而不是与旧内容合并
private func checkAddReplacesDirectory(root: URL) throws {
    let fm = FileManager.default
    let zip = root.appendingPathComponent("add_replace.zip")
    var empty = Data()
    putLE(&empty, 0x06054b50, 4)
    empty.append(Data(count: 18))
    try empty.write(to: zip)

    let docs = root.appendingPathComponent("docs", isDirectory: true)
    let sub = docs.appendingPathComponent("sub", isDirectory: true)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try "old".write(to: docs.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
    try "old2".write(to: sub.appendingPathComponent("old2.txt"), atomically: true, encoding: .utf8)

    try ZipArchive.add([docs], to: zip, inner: "")
    let firstNames = try ZipArchive.list(zip: zip, inner: "docs", showHidden: false)
        .map(\.name).sorted()
    check(firstNames == ["old.md", "sub"], "首次 add 目录内容: \(firstNames)")

    try fm.removeItem(at: docs)
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try "new".write(to: docs.appendingPathComponent("new.md"), atomically: true, encoding: .utf8)
    try "new2".write(to: sub.appendingPathComponent("new2.txt"), atomically: true, encoding: .utf8)

    try ZipArchive.add([docs], to: zip, inner: "")
    let docsNames = try ZipArchive.list(zip: zip, inner: "docs", showHidden: false).map(\.name).sorted()
    let subNames = try ZipArchive.list(zip: zip, inner: "docs/sub", showHidden: false).map(\.name).sorted()
    check(docsNames == ["new.md", "sub"], "替换后 docs 不应残留 old.md: \(docsNames)")
    check(subNames == ["new2.txt"], "替换后 docs/sub 不应残留 old2.txt: \(subNames)")

    let newURL = try ZipArchive.extract(zip: zip, inner: "docs/new.md")
    check(try String(contentsOf: newURL, encoding: .utf8) == "new", "替换后内容应为 new")
    do {
        _ = try ZipArchive.extract(zip: zip, inner: "docs/old.md")
        check(false, "被替换掉的旧条目不应还能解出")
    } catch {
        check((error as? ZipArchive.ZipError) == .malformed, "旧条目应已从包中删除")
    }
}

/// add 删除同名旧条目时，zip -d 的通配模式必须转义，不能误删名字相近的条目
private func checkAddEscapesPattern(root: URL) throws {
    let fm = FileManager.default
    let zip = root.appendingPathComponent("add_escape.zip")
    var empty = Data()
    putLE(&empty, 0x06054b50, 4)
    empty.append(Data(count: 18))
    try empty.write(to: zip)

    let src = root.appendingPathComponent("escape_src", isDirectory: true)
    try fm.createDirectory(at: src, withIntermediateDirectories: true)
    let star = src.appendingPathComponent("star*.txt")
    let starA = src.appendingPathComponent("starA.txt")
    try "old".write(to: star, atomically: true, encoding: .utf8)
    try "keep".write(to: starA, atomically: true, encoding: .utf8)

    try ZipArchive.add([star, starA], to: zip, inner: "")
    try "new".write(to: star, atomically: true, encoding: .utf8)
    try ZipArchive.add([star], to: zip, inner: "")

    let names = try ZipArchive.list(zip: zip, inner: "", showHidden: false).map(\.name).sorted()
    check(names == ["star*.txt", "starA.txt"], "替换 star*.txt 不应误删 starA.txt: \(names)")
    let starAOut = try ZipArchive.extract(zip: zip, inner: "starA.txt")
    check(try String(contentsOf: starAOut, encoding: .utf8) == "keep", "starA.txt 内容应保留")
    let starOut = try ZipArchive.extract(zip: zip, inner: "star*.txt")
    check(try String(contentsOf: starOut, encoding: .utf8) == "new", "star*.txt 应更新为 new")
}

/// 运行全部 ZipArchive 畸形输入/回归检查（供 zip_check/main.swift 调用）
func runArchiveChecks(root: URL) throws {
    let fm = FileManager.default
    let work = root.appendingPathComponent("archive_checks", isDirectory: true)
    try? fm.removeItem(at: work)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    try checkMalformedZip64(root: work)
    try checkZip64ExtraBounds(root: work)
    try checkValidZip64(root: work)
    try checkCRCAndSizeLimit(root: work)
    try checkExtractFailureCleanup(root: work)
    try checkPruneProtectsCached(root: work)
    try checkAddReplacesDirectory(root: work)
    try checkAddEscapesPattern(root: work)
}
