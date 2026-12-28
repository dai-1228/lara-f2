#import "LaraStoreCore.h"
#import <zlib.h>
#import <unistd.h>
#import <sys/sysctl.h>

static uint16_t LaraZipRd16(const uint8_t *p)
{
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t LaraZipRd32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t LaraZipRd64(const uint8_t *p)
{
    return (uint64_t)LaraZipRd32(p) | ((uint64_t)LaraZipRd32(p + 4) << 32);
}

static void LaraZipWr16(NSMutableData *data, uint16_t value)
{
    uint8_t b[2] = {(uint8_t)(value & 0xff), (uint8_t)((value >> 8) & 0xff)};
    [data appendBytes:b length:2];
}

static void LaraZipWr32(NSMutableData *data, uint32_t value)
{
    uint8_t b[4] = {(uint8_t)(value & 0xff), (uint8_t)((value >> 8) & 0xff), (uint8_t)((value >> 16) & 0xff), (uint8_t)((value >> 24) & 0xff)};
    [data appendBytes:b length:4];
}

static void LaraZipWr64(NSMutableData *data, uint64_t value)
{
    LaraZipWr32(data, (uint32_t)(value & 0xffffffff));
    LaraZipWr32(data, (uint32_t)(value >> 32));
}

@interface LaraZipEntry : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSData *nameData;
@property (nonatomic, strong) NSData *extraData;
@property (nonatomic, strong) NSData *commentData;
@property (nonatomic, assign) uint16_t versionMade;
@property (nonatomic, assign) uint16_t versionNeeded;
@property (nonatomic, assign) uint16_t flags;
@property (nonatomic, assign) uint16_t method;
@property (nonatomic, assign) uint16_t modTime;
@property (nonatomic, assign) uint16_t modDate;
@property (nonatomic, assign) uint32_t crc;
@property (nonatomic, assign) uint64_t csize;
@property (nonatomic, assign) uint64_t usize;
@property (nonatomic, assign) uint64_t localOffset;
@property (nonatomic, assign) uint32_t externalAttr;
@end

@implementation LaraZipEntry
@end

static NSData *LaraZipReadAt(NSFileHandle *fh, uint64_t offset, NSUInteger length, NSError **error)
{
    if (length == 0) return [NSData data];
    @try {
        [fh seekToFileOffset:offset];
        NSData *data = [fh readDataOfLength:length];
        if (data.length != length) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is incomplete.");
            return nil;
        }
        return data;
    } @catch (NSException *exception) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not read the downloaded package.");
        return nil;
    }
}

static BOOL LaraZipWriteData(NSFileHandle *fh, NSData *data)
{
    if (!data.length) return YES;
    @try {
        [fh writeData:data];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static NSData *LaraZipInflateRaw(NSData *compressed, uint64_t expectedSize)
{
    if (expectedSize > 32 * 1024 * 1024 || compressed.length > 32 * 1024 * 1024) return nil;
    if (expectedSize == 0) return [NSData data];
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)expectedSize];
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)compressed.bytes;
    stream.avail_in = (uInt)compressed.length;
    stream.next_out = (Bytef *)out.mutableBytes;
    stream.avail_out = (uInt)expectedSize;
    if (inflateInit2(&stream, -15) != Z_OK) return nil;
    int status = inflate(&stream, Z_FINISH);
    uLong produced = stream.total_out;
    inflateEnd(&stream);
    if (status != Z_STREAM_END) return nil;
    out.length = (NSUInteger)produced;
    return out;
}

static NSData *LaraZipExtractEntry(LaraZipEntry *entry, NSFileHandle *src, uint64_t fileSize, NSError **error)
{
    if (entry.csize > 32 * 1024 * 1024) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an unexpected large metadata file.");
        return nil;
    }
    NSData *localHeader = LaraZipReadAt(src, entry.localOffset, 30, error);
    if (!localHeader) return nil;
    const uint8_t *p = localHeader.bytes;
    if (LaraZipRd32(p) != 0x04034b50) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return nil;
    }
    uint16_t nameLen = LaraZipRd16(p + 26);
    uint16_t extraLen = LaraZipRd16(p + 28);
    uint64_t dataOffset = entry.localOffset + 30 + nameLen + extraLen;
    if (dataOffset + entry.csize > fileSize) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return nil;
    }
    NSData *raw = LaraZipReadAt(src, dataOffset, (NSUInteger)entry.csize, error);
    if (!raw) return nil;
    NSData *output = nil;
    if (entry.method == 0) {
        output = raw;
    } else if (entry.method == 8) {
        output = LaraZipInflateRaw(raw, entry.usize);
    }
    if (!output || output.length != entry.usize) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not unpack package metadata.");
        return nil;
    }
    uLong crc = crc32(0L, Z_NULL, 0);
    crc = crc32(crc, output.bytes, (uInt)output.length);
    if ((uint32_t)crc != entry.crc) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package failed verification.");
        return nil;
    }
    return output;
}

static BOOL LaraZipSafePath(NSString *path)
{
    if (!path.length || [path hasPrefix:@"/"] || [path containsString:@"\\"]) return NO;
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    if (!parts.count) return NO;
    for (NSString *part in parts) {
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return NO;
    }
    return YES;
}

static NSData *LaraZipStripZip64Extra(NSData *extra)
{
    if (!extra.length) return [NSData data];
    const uint8_t *p = extra.bytes;
    NSUInteger length = extra.length;
    NSUInteger pos = 0;
    NSMutableData *out = [NSMutableData data];
    while (pos + 4 <= length) {
        uint16_t ident = LaraZipRd16(p + pos);
        uint16_t size = LaraZipRd16(p + pos + 2);
        if (pos + 4 + size > length) return [NSData data];
        if (ident != 0x0001) {
            [out appendBytes:p + pos length:4 + size];
        }
        pos += 4 + size;
    }
    return out;
}

static NSData *LaraZipBuildExtra(NSData *baseExtra, uint64_t usize, uint64_t csize, uint64_t localOffset)
{
    NSMutableData *extra = [NSMutableData dataWithData:LaraZipStripZip64Extra(baseExtra)];
    BOOL sizeOverflow = usize >= 0xffffffffULL || csize >= 0xffffffffULL;
    BOOL offsetOverflow = localOffset >= 0xffffffffULL;
    if (!sizeOverflow && !offsetOverflow) return extra;
    NSMutableData *payload = [NSMutableData data];
    if (usize >= 0xffffffffULL) LaraZipWr64(payload, usize);
    if (csize >= 0xffffffffULL) LaraZipWr64(payload, csize);
    if (offsetOverflow) LaraZipWr64(payload, localOffset);
    LaraZipWr16(extra, 0x0001);
    LaraZipWr16(extra, (uint16_t)payload.length);
    [extra appendData:payload];
    return extra;
}

static BOOL LaraZipWriteStoredEntry(NSFileHandle *outFH, uint64_t *outOffset, NSString *path, NSData *data, LaraZipEntry **outEntry)
{
    NSData *nameData = [path dataUsingEncoding:NSUTF8StringEncoding];
    if (!nameData.length || nameData.length > 65535) return NO;
    uLong crc = crc32(0L, Z_NULL, 0);
    if (data.length) crc = crc32(crc, data.bytes, (uInt)data.length);
    uint64_t localOffset = *outOffset;
    NSMutableData *header = [NSMutableData data];
    LaraZipWr32(header, 0x04034b50);
    LaraZipWr16(header, 20);
    LaraZipWr16(header, 0x0800);
    LaraZipWr16(header, 0);
    LaraZipWr16(header, 0);
    LaraZipWr16(header, 0);
    LaraZipWr32(header, (uint32_t)crc);
    LaraZipWr32(header, (uint32_t)data.length);
    LaraZipWr32(header, (uint32_t)data.length);
    LaraZipWr16(header, (uint16_t)nameData.length);
    LaraZipWr16(header, 0);
    if (!LaraZipWriteData(outFH, header)) return NO;
    if (!LaraZipWriteData(outFH, nameData)) return NO;
    if (!LaraZipWriteData(outFH, data)) return NO;
    *outOffset = localOffset + header.length + nameData.length + data.length;
    if (outEntry) {
        LaraZipEntry *entry = [[LaraZipEntry alloc] init];
        entry.path = path;
        entry.nameData = nameData;
        entry.extraData = [NSData data];
        entry.commentData = [NSData data];
        entry.versionMade = 0x031e;
        entry.versionNeeded = 20;
        entry.flags = 0x0800;
        entry.method = 0;
        entry.modTime = 0;
        entry.modDate = 0;
        entry.crc = (uint32_t)crc;
        entry.csize = data.length;
        entry.usize = data.length;
        entry.localOffset = localOffset;
        entry.externalAttr = 0;
        *outEntry = entry;
    }
    return YES;
}

static uint64_t LaraZipDataDescriptorLength(NSFileHandle *src, uint64_t dataEnd, uint64_t fileSize, LaraZipEntry *entry)
{
    if (!(entry.flags & 0x0008) || dataEnd >= fileSize) return 0;
    uint64_t available = MIN((uint64_t)24, fileSize - dataEnd);
    NSData *head = LaraZipReadAt(src, dataEnd, (NSUInteger)available, NULL);
    if (!head || head.length < 12) return 0;
    const uint8_t *p = head.bytes;
    NSUInteger offset = 0;
    if (head.length >= 4 && LaraZipRd32(p) == 0x08074b50) offset = 4;
    BOOL zip64 = entry.usize >= 0xffffffffULL || entry.csize >= 0xffffffffULL || entry.versionNeeded >= 45;
    NSUInteger need = offset + 4 + (zip64 ? 16 : 8);
    if (head.length < need) return 0;
    uint32_t crc = LaraZipRd32(p + offset);
    uint64_t csize = zip64 ? LaraZipRd64(p + offset + 4) : LaraZipRd32(p + offset + 4);
    uint64_t usize = zip64 ? LaraZipRd64(p + offset + 12) : LaraZipRd32(p + offset + 8);
    if (crc == entry.crc && csize == entry.csize && usize == entry.usize) return need;
    return 0;
}

static BOOL LaraZipCopyRange(NSFileHandle *src, NSFileHandle *outFH, uint64_t offset, uint64_t length, uint64_t *outOffset)
{
    uint64_t remaining = length;
    uint64_t cursor = offset;
    while (remaining > 0) {
        NSUInteger want = (NSUInteger)MIN(remaining, (uint64_t)(512 * 1024));
        NSData *chunk = nil;
        @try {
            [src seekToFileOffset:cursor];
            chunk = [src readDataOfLength:want];
        } @catch (NSException *exception) {
            return NO;
        }
        if (chunk.length != want) return NO;
        if (!LaraZipWriteData(outFH, chunk)) return NO;
        cursor += want;
        remaining -= want;
        *outOffset += want;
    }
    return YES;
}

static BOOL LaraZipCopyStoredOriginal(LaraZipEntry *entry, NSFileHandle *src, NSFileHandle *outFH, uint64_t fileSize, uint64_t *outOffset, LaraZipEntry **outEntry, NSError **error)
{
    if (entry.csize >= 0xffffffffULL || entry.usize >= 0xffffffffULL || entry.nameData.length > 65535) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an oversized stored entry.");
        return NO;
    }
    NSData *localHeader = LaraZipReadAt(src, entry.localOffset, 30, error);
    if (!localHeader) return NO;
    const uint8_t *lp = localHeader.bytes;
    if (LaraZipRd32(lp) != 0x04034b50) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return NO;
    }
    uint16_t lfhNameLen = LaraZipRd16(lp + 26);
    uint16_t lfhExtraLen = LaraZipRd16(lp + 28);
    uint64_t dataOffset = entry.localOffset + 30 + lfhNameLen + lfhExtraLen;
    if (dataOffset + entry.csize > fileSize) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return NO;
    }
    uint16_t flags = entry.flags & ~0x0049U;
    NSMutableData *header = [NSMutableData data];
    LaraZipWr32(header, 0x04034b50);
    LaraZipWr16(header, 20);
    LaraZipWr16(header, flags);
    LaraZipWr16(header, 0);
    LaraZipWr16(header, entry.modTime);
    LaraZipWr16(header, entry.modDate);
    LaraZipWr32(header, entry.crc);
    LaraZipWr32(header, (uint32_t)entry.csize);
    LaraZipWr32(header, (uint32_t)entry.usize);
    LaraZipWr16(header, (uint16_t)entry.nameData.length);
    LaraZipWr16(header, 0);
    uint64_t localOffset = *outOffset;
    if (!LaraZipWriteData(outFH, header) || !LaraZipWriteData(outFH, entry.nameData)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not write the patched package.");
        return NO;
    }
    uint64_t cursor = localOffset + header.length + entry.nameData.length;
    if (!LaraZipCopyRange(src, outFH, dataOffset, entry.csize, &cursor)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not copy a package entry.");
        return NO;
    }
    *outOffset = cursor;
    if (outEntry) {
        LaraZipEntry *copy = [[LaraZipEntry alloc] init];
        copy.path = entry.path;
        copy.nameData = entry.nameData;
        copy.extraData = entry.extraData;
        copy.commentData = entry.commentData;
        copy.versionMade = entry.versionMade;
        copy.versionNeeded = 20;
        copy.flags = flags;
        copy.method = 0;
        copy.modTime = entry.modTime;
        copy.modDate = entry.modDate;
        copy.crc = entry.crc;
        copy.csize = entry.csize;
        copy.usize = entry.usize;
        copy.localOffset = localOffset;
        copy.externalAttr = entry.externalAttr;
        *outEntry = copy;
    }
    return YES;
}

static BOOL LaraZipStreamDeflateOriginal(LaraZipEntry *entry, NSFileHandle *src, NSFileHandle *outFH, uint64_t fileSize, uint64_t *outOffset, LaraZipEntry **outEntry, NSError **error)
{
    if (entry.csize >= 0xffffffffULL || entry.usize >= 0xffffffffULL || entry.nameData.length > 65535) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an oversized compressed entry.");
        return NO;
    }
    NSData *localHeader = LaraZipReadAt(src, entry.localOffset, 30, error);
    if (!localHeader) return NO;
    const uint8_t *lp = localHeader.bytes;
    if (LaraZipRd32(lp) != 0x04034b50) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return NO;
    }
    uint16_t lfhNameLen = LaraZipRd16(lp + 26);
    uint16_t lfhExtraLen = LaraZipRd16(lp + 28);
    uint64_t dataOffset = entry.localOffset + 30 + lfhNameLen + lfhExtraLen;
    if (dataOffset + entry.csize > fileSize) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
        return NO;
    }
    uint16_t flags = (entry.flags & ~0x0041U) | 0x0008U;
    uint64_t localOffset = *outOffset;
    NSMutableData *header = [NSMutableData data];
    LaraZipWr32(header, 0x04034b50);
    LaraZipWr16(header, 20);
    LaraZipWr16(header, flags);
    LaraZipWr16(header, 8);
    LaraZipWr16(header, entry.modTime);
    LaraZipWr16(header, entry.modDate);
    LaraZipWr32(header, 0);
    LaraZipWr32(header, 0);
    LaraZipWr32(header, 0);
    LaraZipWr16(header, (uint16_t)entry.nameData.length);
    LaraZipWr16(header, 0);
    if (!LaraZipWriteData(outFH, header) || !LaraZipWriteData(outFH, entry.nameData)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not write the patched package.");
        return NO;
    }
    uint64_t cursor = localOffset + header.length + entry.nameData.length;
    z_stream inflateStream;
    z_stream deflateStream;
    memset(&inflateStream, 0, sizeof(inflateStream));
    memset(&deflateStream, 0, sizeof(deflateStream));
    if (inflateInit2(&inflateStream, -15) != Z_OK) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not initialize package decompression.");
        return NO;
    }
    if (deflateInit2(&deflateStream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        inflateEnd(&inflateStream);
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not initialize package compression.");
        return NO;
    }
    uint8_t *inputBuffer = malloc(256 * 1024);
    uint8_t *middleBuffer = malloc(256 * 1024);
    uint8_t *outputBuffer = malloc(256 * 1024);
    if (!inputBuffer || !middleBuffer || !outputBuffer) {
        free(inputBuffer);
        free(middleBuffer);
        free(outputBuffer);
        inflateEnd(&inflateStream);
        deflateEnd(&deflateStream);
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not allocate package buffers.");
        return NO;
    }
    uint64_t remainingInput = entry.csize;
    uint64_t inputOffset = dataOffset;
    uint32_t crc = (uint32_t)crc32(0L, Z_NULL, 0);
    uint64_t totalUncompressed = 0;
    uint64_t totalCompressed = 0;
    BOOL ok = YES;
    while (ok) {
        if (inflateStream.avail_in == 0 && remainingInput > 0) {
            NSUInteger want = (NSUInteger)MIN(remainingInput, (uint64_t)(256 * 1024));
            NSData *chunk = LaraZipReadAt(src, inputOffset, want, error);
            if (!chunk) {
                ok = NO;
                break;
            }
            memcpy(inputBuffer, chunk.bytes, chunk.length);
            inflateStream.next_in = inputBuffer;
            inflateStream.avail_in = (uInt)chunk.length;
            inputOffset += chunk.length;
            remainingInput -= chunk.length;
        }
        inflateStream.next_out = middleBuffer;
        inflateStream.avail_out = 256 * 1024;
        int inflateStatus = inflate(&inflateStream, Z_NO_FLUSH);
        if (inflateStatus != Z_OK && inflateStatus != Z_STREAM_END && inflateStatus != Z_BUF_ERROR) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not decompress a package entry.");
            ok = NO;
            break;
        }
        NSUInteger produced = 256 * 1024 - inflateStream.avail_out;
        if (produced > 0) {
            crc = (uint32_t)crc32(crc, middleBuffer, (uInt)produced);
            totalUncompressed += produced;
            deflateStream.next_in = middleBuffer;
            deflateStream.avail_in = (uInt)produced;
            while (deflateStream.avail_in > 0) {
                deflateStream.next_out = outputBuffer;
                deflateStream.avail_out = 256 * 1024;
                int deflateStatus = deflate(&deflateStream, Z_NO_FLUSH);
                if (deflateStatus != Z_OK) {
                    if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not compress a package entry.");
                    ok = NO;
                    break;
                }
                NSUInteger compressed = 256 * 1024 - deflateStream.avail_out;
                if (compressed > 0) {
                    NSData *outputChunk = [NSData dataWithBytes:outputBuffer length:compressed];
                    if (!LaraZipWriteData(outFH, outputChunk)) {
                        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not write the patched package.");
                        ok = NO;
                        break;
                    }
                    totalCompressed += compressed;
                }
            }
            if (!ok) break;
        }
        if (inflateStatus == Z_STREAM_END) break;
        if (inflateStatus == Z_BUF_ERROR && inflateStream.avail_in == 0 && remainingInput == 0 && produced == 0) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The compressed package entry is incomplete.");
            ok = NO;
            break;
        }
    }
    if (ok) {
        deflateStream.next_in = NULL;
        deflateStream.avail_in = 0;
        while (ok) {
            deflateStream.next_out = outputBuffer;
            deflateStream.avail_out = 256 * 1024;
            int deflateStatus = deflate(&deflateStream, Z_FINISH);
            if (deflateStatus != Z_OK && deflateStatus != Z_STREAM_END && deflateStatus != Z_BUF_ERROR) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not finish compressing a package entry.");
                ok = NO;
                break;
            }
            NSUInteger compressed = 256 * 1024 - deflateStream.avail_out;
            if (compressed > 0) {
                NSData *outputChunk = [NSData dataWithBytes:outputBuffer length:compressed];
                if (!LaraZipWriteData(outFH, outputChunk)) {
                    if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not write the patched package.");
                    ok = NO;
                    break;
                }
                totalCompressed += compressed;
            }
            if (deflateStatus == Z_STREAM_END) break;
            if (deflateStatus == Z_BUF_ERROR && compressed == 0) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not finish compressing a package entry.");
                ok = NO;
                break;
            }
        }
    }
    free(inputBuffer);
    free(middleBuffer);
    free(outputBuffer);
    inflateEnd(&inflateStream);
    deflateEnd(&deflateStream);
    if (!ok) return NO;
    if (totalUncompressed != entry.usize || crc != entry.crc) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"A package entry failed verification while repacking.");
        return NO;
    }
    if (totalCompressed >= 0xffffffffULL) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The repacked package is too large.");
        return NO;
    }
    NSMutableData *descriptor = [NSMutableData data];
    LaraZipWr32(descriptor, 0x08074b50);
    LaraZipWr32(descriptor, crc);
    LaraZipWr32(descriptor, (uint32_t)totalCompressed);
    LaraZipWr32(descriptor, (uint32_t)totalUncompressed);
    if (!LaraZipWriteData(outFH, descriptor)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not write the patched package.");
        return NO;
    }
    *outOffset = cursor + totalCompressed + descriptor.length;
    if (outEntry) {
        LaraZipEntry *copy = [[LaraZipEntry alloc] init];
        copy.path = entry.path;
        copy.nameData = entry.nameData;
        copy.extraData = entry.extraData;
        copy.commentData = entry.commentData;
        copy.versionMade = entry.versionMade;
        copy.versionNeeded = 20;
        copy.flags = flags;
        copy.method = 8;
        copy.modTime = entry.modTime;
        copy.modDate = entry.modDate;
        copy.crc = crc;
        copy.csize = totalCompressed;
        copy.usize = totalUncompressed;
        copy.localOffset = localOffset;
        copy.externalAttr = entry.externalAttr;
        *outEntry = copy;
    }
    return YES;
}

BOOL LaraPatchIPA(NSString *ipaPath, NSData *metadata, NSArray<NSData *> *sinfs, NSString *expectedBundleID, NSDictionary<NSString *, id> * _Nullable * _Nullable outInfo, NSError **error)
{
    if (!ipaPath.length || !metadata.length || !sinfs.count) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is missing required information.");
        return NO;
    }
    NSFileHandle *src = [NSFileHandle fileHandleForReadingAtPath:ipaPath];
    if (!src) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not open the downloaded package.");
        return NO;
    }
    uint64_t fileSize = [src seekToEndOfFile];
    if (fileSize < 22) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is invalid.");
        return NO;
    }
    uint64_t tailLen = MIN(fileSize, (uint64_t)(65557 + 22));
    NSData *tail = LaraZipReadAt(src, fileSize - tailLen, (NSUInteger)tailLen, error);
    if (!tail) return NO;
    const uint8_t *tailBytes = tail.bytes;
    NSInteger eocdIndex = -1;
    for (NSInteger i = (NSInteger)tail.length - 22; i >= 0; i--) {
        if (LaraZipRd32(tailBytes + i) == 0x06054b50) {
            uint16_t commentLen = LaraZipRd16(tailBytes + i + 20);
            if ((NSUInteger)i + 22 + commentLen <= tail.length) {
                eocdIndex = i;
                break;
            }
        }
    }
    if (eocdIndex < 0) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded file is not a valid IPA.");
        return NO;
    }
    uint64_t eocdAbsolute = fileSize - tailLen + (uint64_t)eocdIndex;
    uint64_t entriesTotal = LaraZipRd16(tailBytes + eocdIndex + 10);
    uint64_t cdSize = LaraZipRd32(tailBytes + eocdIndex + 12);
    uint64_t cdOffset = LaraZipRd32(tailBytes + eocdIndex + 16);
    if (entriesTotal == 0xffff || cdSize == 0xffffffffULL || cdOffset == 0xffffffffULL) {
        if (eocdAbsolute < 20) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is invalid.");
            return NO;
        }
        NSData *locator = LaraZipReadAt(src, eocdAbsolute - 20, 20, error);
        if (!locator) return NO;
        if (LaraZipRd32(locator.bytes) == 0x07064b50) {
            uint64_t z64Offset = LaraZipRd64((const uint8_t *)locator.bytes + 8);
            NSData *z64 = LaraZipReadAt(src, z64Offset, 56, error);
            if (!z64) return NO;
            if (LaraZipRd32(z64.bytes) == 0x06064b50) {
                entriesTotal = LaraZipRd64((const uint8_t *)z64.bytes + 32);
                cdSize = LaraZipRd64((const uint8_t *)z64.bytes + 40);
                cdOffset = LaraZipRd64((const uint8_t *)z64.bytes + 48);
            }
        }
    }
    if (entriesTotal > 1000000 || cdSize > 512ULL * 1024 * 1024 || cdOffset + cdSize > fileSize) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is invalid.");
        return NO;
    }
    NSData *cd = LaraZipReadAt(src, cdOffset, (NSUInteger)cdSize, error);
    if (!cd) return NO;
    const uint8_t *cdBytes = cd.bytes;
    NSUInteger pos = 0;
    NSMutableArray<LaraZipEntry *> *entries = [NSMutableArray arrayWithCapacity:(NSUInteger)entriesTotal];
    for (uint64_t index = 0; index < entriesTotal; index++) {
        if (pos + 46 > cd.length || LaraZipRd32(cdBytes + pos) != 0x02014b50) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
            return NO;
        }
        const uint8_t *p = cdBytes + pos;
        uint16_t versionMade = LaraZipRd16(p + 4);
        uint16_t versionNeeded = LaraZipRd16(p + 6);
        uint16_t flags = LaraZipRd16(p + 8);
        uint16_t method = LaraZipRd16(p + 10);
        uint16_t modTime = LaraZipRd16(p + 12);
        uint16_t modDate = LaraZipRd16(p + 14);
        uint32_t crc = LaraZipRd32(p + 16);
        uint32_t csize32 = LaraZipRd32(p + 20);
        uint32_t usize32 = LaraZipRd32(p + 24);
        uint16_t nameLen = LaraZipRd16(p + 28);
        uint16_t extraLen = LaraZipRd16(p + 30);
        uint16_t commentLen = LaraZipRd16(p + 32);
        uint16_t diskStart = LaraZipRd16(p + 34);
        uint32_t externalAttr = LaraZipRd32(p + 38);
        uint32_t localOffset32 = LaraZipRd32(p + 42);
        if (pos + 46 + nameLen + extraLen + commentLen > cd.length) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
            return NO;
        }
        NSData *nameData = [cd subdataWithRange:NSMakeRange(pos + 46, nameLen)];
        NSData *extraData = [cd subdataWithRange:NSMakeRange(pos + 46 + nameLen, extraLen)];
        NSData *commentData = [cd subdataWithRange:NSMakeRange(pos + 46 + nameLen + extraLen, commentLen)];
        NSString *path = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
        if (!path) path = [[NSString alloc] initWithData:nameData encoding:NSISOLatin1StringEncoding] ?: @"";
        uint64_t usize = usize32;
        uint64_t csize = csize32;
        uint64_t localOffset = localOffset32;
        if (usize32 == 0xffffffffULL || csize32 == 0xffffffffULL || localOffset32 == 0xffffffffULL || diskStart == 0xffff) {
            const uint8_t *ep = extraData.bytes;
            NSUInteger epos = 0;
            NSUInteger elen = extraData.length;
            while (epos + 4 <= elen) {
                uint16_t eid = LaraZipRd16(ep + epos);
                uint16_t esz = LaraZipRd16(ep + epos + 2);
                epos += 4;
                if (epos + esz > elen) break;
                if (eid == 0x0001) {
                    NSUInteger fp = epos;
                    NSUInteger fend = epos + esz;
                    if (usize32 == 0xffffffffULL && fp + 8 <= fend) {
                        usize = LaraZipRd64(ep + fp);
                        fp += 8;
                    }
                    if (csize32 == 0xffffffffULL && fp + 8 <= fend) {
                        csize = LaraZipRd64(ep + fp);
                        fp += 8;
                    }
                    if (localOffset32 == 0xffffffffULL && fp + 8 <= fend) {
                        localOffset = LaraZipRd64(ep + fp);
                        fp += 8;
                    }
                    break;
                }
                epos += esz;
            }
        }
        LaraZipEntry *entry = [[LaraZipEntry alloc] init];
        entry.path = path;
        entry.nameData = nameData;
        entry.extraData = extraData;
        entry.commentData = commentData;
        entry.versionMade = versionMade;
        entry.versionNeeded = versionNeeded;
        entry.flags = flags;
        entry.method = method;
        entry.modTime = modTime;
        entry.modDate = modDate;
        entry.crc = crc;
        entry.csize = csize;
        entry.usize = usize;
        entry.localOffset = localOffset;
        entry.externalAttr = externalAttr;
        [entries addObject:entry];
        pos += 46 + nameLen + extraLen + commentLen;
    }

    LaraZipEntry *infoEntry = nil;
    for (LaraZipEntry *entry in entries) {
        NSArray<NSString *> *parts = [entry.path componentsSeparatedByString:@"/"];
        if (parts.count == 3 && [parts[0] isEqualToString:@"Payload"] && [parts[1] hasSuffix:@".app"] && [parts[2] isEqualToString:@"Info.plist"]) {
            infoEntry = entry;
            break;
        }
    }
    if (!infoEntry) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package does not contain an app.");
        return NO;
    }
    NSData *infoData = LaraZipExtractEntry(infoEntry, src, fileSize, error);
    if (!infoData) return NO;
    NSDictionary *info = LaraPlistDictionary(infoData);
    if (![info isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package has an invalid Info.plist.");
        return NO;
    }
    NSArray<NSString *> *infoParts = [infoEntry.path componentsSeparatedByString:@"/"];
    NSString *appFolder = infoParts[1];
    NSString *bundleID = LaraPlistString(info[@"CFBundleIdentifier"]) ?: @"";
    if (expectedBundleID.length && ![bundleID isEqualToString:expectedBundleID]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded app does not match the selected app.");
        return NO;
    }
    NSString *appName = LaraPlistString(info[@"CFBundleDisplayName"]) ?: LaraPlistString(info[@"CFBundleName"]) ?: bundleID;
    NSString *version = LaraPlistString(info[@"CFBundleShortVersionString"]) ?: @"";
    NSString *executable = LaraPlistString(info[@"CFBundleExecutable"]) ?: @"";
    NSString *buildVersion = LaraPlistString(info[@"CFBundleVersion"]) ?: @"";
    NSString *minimumOS = LaraPlistString(info[@"MinimumOSVersion"]) ?: @"";
    NSArray *deviceFamilies = [info[@"UIDeviceFamily"] isKindOfClass:[NSArray class]] ? info[@"UIDeviceFamily"] : nil;
    NSArray *supportedDevices = [info[@"UISupportedDevices"] isKindOfClass:[NSArray class]] ? info[@"UISupportedDevices"] : nil;
    char machine[128] = {0};
    size_t machineLen = sizeof(machine);
    if (sysctlbyname("hw.machine", machine, &machineLen, NULL, 0) != 0) machine[0] = '\0';
    NSString *device = [NSString stringWithUTF8String:machine] ?: @"?";
    BOOL deviceSupported = !supportedDevices.count || [supportedDevices containsObject:device];
    LaraCoreLog(@"package info bundle=%@ version=%@ build=%@ minOS=%@ families=%@ supportedDevices=%lu device=%@ deviceSupported=%d",
                bundleID ?: @"?", version ?: @"?", buildVersion ?: @"?", minimumOS ?: @"?",
                [deviceFamilies componentsJoinedByString:@","] ?: @"?", (unsigned long)supportedDevices.count,
                device, deviceSupported ? 1 : 0);
    NSMutableDictionary<NSString *, NSData *> *replacements = [NSMutableDictionary dictionary];
    replacements[@"iTunesMetadata.plist"] = metadata;

    LaraZipEntry *manifestEntry = nil;
    for (LaraZipEntry *entry in entries) {
        NSArray<NSString *> *parts = [entry.path componentsSeparatedByString:@"/"];
        if (parts.count == 4 && [parts[0] isEqualToString:@"Payload"] && [parts[1] isEqualToString:appFolder] &&
            [parts[2] isEqualToString:@"SC_Info"] && [parts[3] isEqualToString:@"Manifest.plist"]) {
            manifestEntry = entry;
            break;
        }
    }
    if (manifestEntry) {
        NSData *manifestData = LaraZipExtractEntry(manifestEntry, src, fileSize, error);
        if (!manifestData) return NO;
        NSDictionary *manifest = LaraPlistDictionary(manifestData);
        NSArray *sinfPaths = [manifest isKindOfClass:[NSDictionary class]] && [manifest[@"SinfPaths"] isKindOfClass:[NSArray class]] ? manifest[@"SinfPaths"] : nil;
        if (!sinfPaths.count || sinfPaths.count != sinfs.count) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package license list does not match the download license.");
            return NO;
        }
        for (NSUInteger i = 0; i < sinfPaths.count; i++) {
            NSString *relative = [sinfPaths[i] isKindOfClass:[NSString class]] ? sinfPaths[i] : nil;
            if (!relative.length || [relative hasPrefix:@"/"] || ![relative hasSuffix:@".sinf"]) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an invalid license path.");
                return NO;
            }
            NSString *fullPath = [NSString stringWithFormat:@"Payload/%@/%@", appFolder, relative];
            if (!LaraZipSafePath(fullPath)) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an invalid license path.");
                return NO;
            }
            replacements[fullPath] = sinfs[i];
        }
    } else {
        LaraZipEntry *suppEntry = nil;
        LaraZipEntry *sinfEntry = nil;
        for (LaraZipEntry *entry in entries) {
            NSArray<NSString *> *parts = [entry.path componentsSeparatedByString:@"/"];
            if (parts.count == 4 && [parts[0] isEqualToString:@"Payload"] && [parts[1] isEqualToString:appFolder] && [parts[2] isEqualToString:@"SC_Info"]) {
                if ([parts[3] hasSuffix:@".supp"] && !suppEntry) suppEntry = entry;
                if ([parts[3] hasSuffix:@".sinf"] && !sinfEntry) sinfEntry = entry;
            }
        }
        LaraZipEntry *sourceEntry = suppEntry ?: sinfEntry;
        if (sourceEntry) {
            NSString *sinfPath = sourceEntry.path;
            if ([sinfPath hasSuffix:@".supp"]) {
                sinfPath = [[sinfPath stringByDeletingPathExtension] stringByAppendingString:@".sinf"];
            }
            NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"\\.v[0-9]+(\\.sinf)$" options:0 error:nil];
            sinfPath = [regex stringByReplacingMatchesInString:sinfPath options:0 range:NSMakeRange(0, sinfPath.length) withTemplate:@"$1"];
            if (!LaraZipSafePath(sinfPath)) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an invalid license path.");
                return NO;
            }
            replacements[sinfPath] = sinfs[0];
        } else if (executable.length) {
            NSString *sinfPath = [NSString stringWithFormat:@"Payload/%@/SC_Info/%@.sinf", appFolder, executable];
            if (!LaraZipSafePath(sinfPath)) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an invalid license path.");
                return NO;
            }
            replacements[sinfPath] = sinfs[0];
        } else {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package is missing its download license location.");
            return NO;
        }
    }

    LaraCoreLog(@"package license manifest=%d sinfs=%lu targets=%lu", manifestEntry ? 1 : 0, (unsigned long)sinfs.count, (unsigned long)replacements.count);
    NSString *outPath = [ipaPath stringByAppendingString:@".patched"];
    [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
    if (![[NSFileManager defaultManager] createFileAtPath:outPath contents:nil attributes:nil]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not create the patched package.");
        return NO;
    }
    NSFileHandle *outFH = [NSFileHandle fileHandleForWritingAtPath:outPath];
    if (!outFH) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not open the patched package.");
        return NO;
    }
    uint64_t outOffset = 0;
    NSMutableArray<LaraZipEntry *> *outputEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *handled = [NSMutableSet set];
    BOOL ok = YES;
    for (LaraZipEntry *entry in entries) {
        if (!ok) break;
        NSData *replacement = replacements[entry.path];
        if (replacement) {
            LaraZipEntry *newEntry = nil;
            ok = LaraZipWriteStoredEntry(outFH, &outOffset, entry.path, replacement, &newEntry);
            if (ok && newEntry) [outputEntries addObject:newEntry];
            [handled addObject:entry.path];
        } else if (entry.method == 8) {
            LaraZipEntry *newEntry = nil;
            ok = LaraZipStreamDeflateOriginal(entry, src, outFH, fileSize, &outOffset, &newEntry, error);
            if (ok && newEntry) [outputEntries addObject:newEntry];
        } else if (entry.method == 0) {
            LaraZipEntry *newEntry = nil;
            ok = LaraZipCopyStoredOriginal(entry, src, outFH, fileSize, &outOffset, &newEntry, error);
            if (ok && newEntry) [outputEntries addObject:newEntry];
        } else {
            NSData *localHeader = LaraZipReadAt(src, entry.localOffset, 30, error);
            if (!localHeader) {
                ok = NO;
                break;
            }
            const uint8_t *lp = localHeader.bytes;
            if (LaraZipRd32(lp) != 0x04034b50) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
                ok = NO;
                break;
            }
            uint16_t lfhNameLen = LaraZipRd16(lp + 26);
            uint16_t lfhExtraLen = LaraZipRd16(lp + 28);
            uint64_t total = 30 + (uint64_t)lfhNameLen + (uint64_t)lfhExtraLen + entry.csize;
            total += LaraZipDataDescriptorLength(src, entry.localOffset + total, fileSize, entry);
            if (entry.localOffset + total > fileSize) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The downloaded package is damaged.");
                ok = NO;
                break;
            }
            uint64_t newOffset = outOffset;
            ok = LaraZipCopyRange(src, outFH, entry.localOffset, total, &outOffset);
            if (ok) {
                LaraZipEntry *copy = [[LaraZipEntry alloc] init];
                copy.path = entry.path;
                copy.nameData = entry.nameData;
                copy.extraData = entry.extraData;
                copy.commentData = entry.commentData;
                copy.versionMade = entry.versionMade;
                copy.versionNeeded = entry.versionNeeded;
                copy.flags = entry.flags;
                copy.method = entry.method;
                copy.modTime = entry.modTime;
                copy.modDate = entry.modDate;
                copy.crc = entry.crc;
                copy.csize = entry.csize;
                copy.usize = entry.usize;
                copy.localOffset = newOffset;
                copy.externalAttr = entry.externalAttr;
                [outputEntries addObject:copy];
            }
        }
    }
    if (ok) {
        NSArray<NSString *> *remaining = [[replacements.allKeys filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *path, NSDictionary *bindings) {
            return ![handled containsObject:path];
        }]] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *path in remaining) {
            if (!LaraZipSafePath(path)) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package contains an invalid file path.");
                ok = NO;
                break;
            }
            LaraZipEntry *newEntry = nil;
            ok = LaraZipWriteStoredEntry(outFH, &outOffset, path, replacements[path], &newEntry);
            if (!ok) break;
            if (newEntry) [outputEntries addObject:newEntry];
        }
    }
    uint64_t cdStart = outOffset;
    uint64_t outCDSize = 0;
    if (ok) {
        for (LaraZipEntry *entry in outputEntries) {
            BOOL sizeOverflow = entry.usize >= 0xffffffffULL || entry.csize >= 0xffffffffULL;
            BOOL offsetOverflow = entry.localOffset >= 0xffffffffULL;
            NSData *extra = LaraZipBuildExtra(entry.extraData, entry.usize, entry.csize, entry.localOffset);
            if (extra.length > 65535 || entry.nameData.length > 65535) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The package is too large to repackage.");
                ok = NO;
                break;
            }
            NSMutableData *record = [NSMutableData data];
            LaraZipWr32(record, 0x02014b50);
            LaraZipWr16(record, entry.versionMade ?: 0x031e);
            LaraZipWr16(record, (sizeOverflow || offsetOverflow) ? 45 : 20);
            LaraZipWr16(record, entry.flags);
            LaraZipWr16(record, entry.method);
            LaraZipWr16(record, entry.modTime);
            LaraZipWr16(record, entry.modDate);
            LaraZipWr32(record, entry.crc);
            LaraZipWr32(record, entry.csize >= 0xffffffffULL ? 0xffffffffU : (uint32_t)entry.csize);
            LaraZipWr32(record, entry.usize >= 0xffffffffULL ? 0xffffffffU : (uint32_t)entry.usize);
            LaraZipWr16(record, (uint16_t)entry.nameData.length);
            LaraZipWr16(record, (uint16_t)extra.length);
            LaraZipWr16(record, (uint16_t)entry.commentData.length);
            LaraZipWr16(record, 0);
            LaraZipWr16(record, 0);
            LaraZipWr32(record, entry.externalAttr);
            LaraZipWr32(record, entry.localOffset >= 0xffffffffULL ? 0xffffffffU : (uint32_t)entry.localOffset);
            [record appendData:entry.nameData];
            [record appendData:extra];
            [record appendData:entry.commentData];
            if (!LaraZipWriteData(outFH, record)) {
                if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not finish writing the package.");
                ok = NO;
                break;
            }
            outCDSize += record.length;
        }
    }
    if (ok) {
        uint64_t count = outputEntries.count;
        BOOL needZip64 = count >= 0xffff || outCDSize >= 0xffffffffULL || cdStart >= 0xffffffffULL;
        if (needZip64) {
            uint64_t z64Offset = outOffset;
            NSMutableData *z64 = [NSMutableData data];
            LaraZipWr32(z64, 0x06064b50);
            LaraZipWr64(z64, 44);
            LaraZipWr16(z64, 45);
            LaraZipWr16(z64, 45);
            LaraZipWr32(z64, 0);
            LaraZipWr32(z64, 0);
            LaraZipWr64(z64, count);
            LaraZipWr64(z64, count);
            LaraZipWr64(z64, outCDSize);
            LaraZipWr64(z64, cdStart);
            NSMutableData *locator = [NSMutableData data];
            LaraZipWr32(locator, 0x07064b50);
            LaraZipWr32(locator, 0);
            LaraZipWr64(locator, z64Offset);
            LaraZipWr32(locator, 1);
            ok = LaraZipWriteData(outFH, z64) && LaraZipWriteData(outFH, locator);
        }
        if (ok) {
            NSMutableData *eocd = [NSMutableData data];
            LaraZipWr32(eocd, 0x06054b50);
            LaraZipWr16(eocd, 0);
            LaraZipWr16(eocd, 0);
            LaraZipWr16(eocd, needZip64 ? 0xffff : (uint16_t)count);
            LaraZipWr16(eocd, needZip64 ? 0xffff : (uint16_t)count);
            LaraZipWr32(eocd, needZip64 ? 0xffffffffU : (uint32_t)outCDSize);
            LaraZipWr32(eocd, needZip64 ? 0xffffffffU : (uint32_t)cdStart);
            LaraZipWr16(eocd, 0);
            ok = LaraZipWriteData(outFH, eocd);
        }
        if (!ok && error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not finish writing the package.");
    }
    @try {
        [outFH closeFile];
        [src closeFile];
    } @catch (__unused NSException *exception) {
    }
    if (!ok) {
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        return NO;
    }
    NSError *replaceError = nil;
    if (![[NSFileManager defaultManager] replaceItemAtURL:[NSURL fileURLWithPath:ipaPath] withItemAtURL:[NSURL fileURLWithPath:outPath] backupItemName:nil options:0 resultingItemURL:nil error:&replaceError]) {
        [[NSFileManager defaultManager] removeItemAtPath:ipaPath error:nil];
        if (![[NSFileManager defaultManager] moveItemAtPath:outPath toPath:ipaPath error:&replaceError]) {
            [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not replace the patched package.");
            return NO;
        }
    }
    if (outInfo) {
        *outInfo = @{@"bundleID": bundleID ?: @"", @"name": appName ?: @"", @"version": version ?: @"", @"executable": executable ?: @""};
    }
    LaraCoreLog(@"package patched bundle=%@ version=%@", bundleID ?: @"?", version ?: @"?");
    return YES;
}
