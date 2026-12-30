//! Linux errno values and mapping from core/tape error sets to FUSE reply
//! error numbers (negated by the reply builder before writing OutHeader.error).

const std = @import("std");
const errors = @This();

pub const EINTR: i32 = 4;
pub const EIO: i32 = 5;
pub const EBADF: i32 = 9;
pub const EAGAIN: i32 = 11;
pub const ENOMEM: i32 = 12;
pub const EACCES: i32 = 13;
pub const EEXIST: i32 = 17;
pub const ENOENT: i32 = 2;
pub const ENOTDIR: i32 = 20;
pub const EISDIR: i32 = 21;
pub const EINVAL: i32 = 22;
pub const EFBIG: i32 = 27;
pub const ENOSPC: i32 = 28;
pub const EROFS: i32 = 30;
pub const ENAMETOOLONG: i32 = 36;
pub const ENOSYS: i32 = 38;
pub const ENOTEMPTY: i32 = 39;
pub const EOVERFLOW: i32 = 75;
pub const EOPNOTSUPP: i32 = 95;

pub fn errnoFromError(err: anyerror) i32 {
    return switch (err) {
        error.NotFound, error.JobNotFound => ENOENT,
        error.AlreadyExists => EEXIST,
        error.NotDir => ENOTDIR,
        error.IsDir => EISDIR,
        error.NotEmpty => ENOTEMPTY,
        error.NotSymlink, error.NotFile, error.InvalidName, error.InvalidArgument => EINVAL,
        error.NameTooLong => ENAMETOOLONG,
        error.NotSupported => EOPNOTSUPP,
        error.TooLarge, error.FileTooBig => EFBIG,
        error.InvalidState,
        error.NoTapeBackend,
        error.TapeMissing,
        error.TapeUnavailable,
        error.TapeNotFound,
        error.NoUsableTape,
        error.LoadFailed,
        error.WriteFailed,
        error.ReadFailed,
        error.StagingDataMissing,
        error.ChecksumMismatch,
        error.InvalidMagic,
        error.UnsupportedVersion,
        error.Truncated,
        error.InvalidRecord,
        => EIO,
        error.OutOfMemory => ENOMEM,
        error.NoSpaceLeft, error.DiskQuota, error.Full => ENOSPC,
        error.ReadOnly => EROFS,
        error.AccessDenied, error.PermissionDenied => EACCES,
        error.WouldBlock => EAGAIN,
        error.Interrupted => EINTR,
        else => EIO,
    };
}

test "fuse errors: core errors map to errno" {
    try std.testing.expectEqual(@as(i32, 2), errors.errnoFromError(error.NotFound));
    try std.testing.expectEqual(@as(i32, 17), errors.errnoFromError(error.AlreadyExists));
    try std.testing.expectEqual(@as(i32, 20), errors.errnoFromError(error.NotDir));
    try std.testing.expectEqual(@as(i32, 21), errors.errnoFromError(error.IsDir));
    try std.testing.expectEqual(@as(i32, 39), errors.errnoFromError(error.NotEmpty));
    try std.testing.expectEqual(@as(i32, 22), errors.errnoFromError(error.NotSymlink));
    try std.testing.expectEqual(@as(i32, 22), errors.errnoFromError(error.NotFile));
    try std.testing.expectEqual(@as(i32, 22), errors.errnoFromError(error.InvalidName));
    try std.testing.expectEqual(@as(i32, 36), errors.errnoFromError(error.NameTooLong));
    try std.testing.expectEqual(@as(i32, 22), errors.errnoFromError(error.InvalidArgument));
    try std.testing.expectEqual(@as(i32, 95), errors.errnoFromError(error.NotSupported));
    try std.testing.expectEqual(@as(i32, 27), errors.errnoFromError(error.TooLarge));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.InvalidState));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.TapeMissing));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.NoTapeBackend));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.TapeUnavailable));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.TapeNotFound));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.NoUsableTape));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.LoadFailed));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.WriteFailed));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.ReadFailed));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.ChecksumMismatch));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.InvalidMagic));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.UnsupportedVersion));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.Truncated));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.InvalidRecord));
    try std.testing.expectEqual(@as(i32, 12), errors.errnoFromError(error.OutOfMemory));
    try std.testing.expectEqual(@as(i32, 28), errors.errnoFromError(error.NoSpaceLeft));
    try std.testing.expectEqual(@as(i32, 28), errors.errnoFromError(error.DiskQuota));
    try std.testing.expectEqual(@as(i32, 28), errors.errnoFromError(error.Full));
    try std.testing.expectEqual(@as(i32, 30), errors.errnoFromError(error.ReadOnly));
    try std.testing.expectEqual(@as(i32, 13), errors.errnoFromError(error.AccessDenied));
    try std.testing.expectEqual(@as(i32, 13), errors.errnoFromError(error.PermissionDenied));
    try std.testing.expectEqual(@as(i32, 27), errors.errnoFromError(error.FileTooBig));
    try std.testing.expectEqual(@as(i32, 11), errors.errnoFromError(error.WouldBlock));
    try std.testing.expectEqual(@as(i32, 4), errors.errnoFromError(error.Interrupted));
    try std.testing.expectEqual(@as(i32, 2), errors.errnoFromError(error.JobNotFound));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.SomeUnknownError));
    try std.testing.expectEqual(@as(i32, 5), errors.errnoFromError(error.Unexpected));
}

test "fuse errors: errno constants" {
    try std.testing.expectEqual(@as(i32, 2), errors.ENOENT);
    try std.testing.expectEqual(@as(i32, 13), errors.EACCES);
    try std.testing.expectEqual(@as(i32, 17), errors.EEXIST);
    try std.testing.expectEqual(@as(i32, 20), errors.ENOTDIR);
    try std.testing.expectEqual(@as(i32, 21), errors.EISDIR);
    try std.testing.expectEqual(@as(i32, 22), errors.EINVAL);
    try std.testing.expectEqual(@as(i32, 27), errors.EFBIG);
    try std.testing.expectEqual(@as(i32, 28), errors.ENOSPC);
    try std.testing.expectEqual(@as(i32, 30), errors.EROFS);
    try std.testing.expectEqual(@as(i32, 36), errors.ENAMETOOLONG);
    try std.testing.expectEqual(@as(i32, 38), errors.ENOSYS);
    try std.testing.expectEqual(@as(i32, 39), errors.ENOTEMPTY);
    try std.testing.expectEqual(@as(i32, 11), errors.EAGAIN);
    try std.testing.expectEqual(@as(i32, 4), errors.EINTR);
    try std.testing.expectEqual(@as(i32, 12), errors.ENOMEM);
    try std.testing.expectEqual(@as(i32, 5), errors.EIO);
    try std.testing.expectEqual(@as(i32, 95), errors.EOPNOTSUPP);
    try std.testing.expectEqual(@as(i32, 9), errors.EBADF);
    try std.testing.expectEqual(@as(i32, 75), errors.EOVERFLOW);
}
