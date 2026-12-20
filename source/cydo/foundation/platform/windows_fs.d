module cydo.foundation.platform.windows_fs;

version (Windows):

import core.sys.windows.windows;
import cydo.foundation.platform.fs : BirthFileMetadata, FileKind, isMissingPathError, PathMetadata;
import std.exception : enforce;
import std.file : FileException;
import std.path : buildPath;
import std.utf : toUTF16z, toUTF8;

pragma (lib, "advapi32.lib");

package(cydo) string requiredProfilePath(string variable)
{
	import std.path : isAbsolute;
	import std.process : environment;

	auto path = environment.get(variable);
	enforce(path.length > 0, "CyDo requires a nonempty " ~ variable);
	enforce(isAbsolute(path), "CyDo requires an absolute " ~ variable ~ ": " ~ path);
	return path;
}

string userConfigDir()
{
	return buildPath(requiredProfilePath("APPDATA"), "cydo");
}

string userStateDir()
{
	return buildPath(requiredProfilePath("LOCALAPPDATA"), "cydo");
}

private string ordinaryPath(string path)
{
	import std.algorithm : startsWith;

	// DOS device and NT substitute names use the same four-character prefix length.
	if (path.startsWith(`\\?\UNC\`) || path.startsWith(`\??\UNC\`))
		return `\\` ~ path[8 .. $];
	if (path.startsWith(`\\?\`) || path.startsWith(`\??\`))
		return path[4 .. $];
	return path;
}

private enum shareAll = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;

private HANDLE openPath(string path, DWORD access, DWORD flags = 0)
{
	return CreateFileW(path.toUTF16z, access, shareAll, null, OPEN_EXISTING,
		FILE_FLAG_BACKUP_SEMANTICS | flags, null);
}

package(cydo) string finalPath(HANDLE handle, string path)
{
	auto capacity = GetFinalPathNameByHandleW(handle, null, 0, 0);
	if (!capacity)
		throw new FileException(path, GetLastError());
	auto buffer = new wchar[capacity];
	auto length = GetFinalPathNameByHandleW(handle, buffer.ptr, capacity, 0);
	if (!length)
		throw new FileException(path, GetLastError());
	enforce(length < capacity, "Final path changed while resolving " ~ path);
	return ordinaryPath(buffer[0 .. length].toUTF8);
}

string realPath(string path)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);
	return finalPath(handle, path);
}

struct FileIdentity
{
	ulong volume;
	ulong[2] id;
}

private FileIdentity fileIdentity(HANDLE handle, string path)
{
	FileIdentity identity;
	if (!GetFileInformationByHandleEx(handle, FILE_INFO_BY_HANDLE_CLASS.FileIdInfo, &identity, identity.sizeof))
		throw new FileException(path, GetLastError());
	return identity;
}

FileIdentity fileIdentity(string path)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);
	return fileIdentity(handle, path);
}

bool attributesAreDirectory(uint attributes)
{
	return (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

package(cydo) FileKind windowsFileKind(uint attributes, uint reparseTag = 0)
{
	if (reparseTag == IO_REPARSE_TAG_SYMLINK || reparseTag == IO_REPARSE_TAG_MOUNT_POINT)
		return FileKind.symlink;
	if (attributesAreDirectory(attributes))
		return FileKind.directory;
	if (attributes & FILE_ATTRIBUTE_DEVICE)
		return FileKind.other;
	return FileKind.file;
}

package(cydo) PathMetadata targetMetadata(string path)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);

	BY_HANDLE_FILE_INFORMATION info;
	check(GetFileInformationByHandle(handle, &info), path);
	return PathMetadata(windowsFileKind(info.dwFileAttributes), info.dwFileAttributes,
		size: cast(long) fileSize(info));
}

private ulong fileSize(ref const BY_HANDLE_FILE_INFORMATION info)
{
	return (cast(ulong) info.nFileSizeHigh << 32) | info.nFileSizeLow;
}

package(cydo) uint pathAttributesNoFollow(string path)
{
	auto attributes = GetFileAttributesW(path.toUTF16z);
	if (attributes == INVALID_FILE_ATTRIBUTES)
		throw new FileException(path, GetLastError());
	return attributes;
}

private struct FileAttributeTag
{
	DWORD attributes;
	DWORD tag;
}

private bool queryFileAttributeTag(HANDLE handle, out FileAttributeTag info)
{
	return GetFileInformationByHandleEx(handle, FILE_INFO_BY_HANDLE_CLASS.FileAttributeTagInfo,
		&info, info.sizeof) != 0;
}

FileKind fileKindNoFollow(string path)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);

	FileAttributeTag tagged;
	check(queryFileAttributeTag(handle, tagged), path);
	return windowsFileKind(tagged.attributes, tagged.tag);
}

bool pathExists(string path)
{
	import cydo.foundation.platform.path : existingPathAttributes;

	return existingPathAttributes(path) != 0;
}

bool pathIsDirectory(string path)
{
	return targetMetadata(path).kind == FileKind.directory;
}

bool pathIsFile(string path)
{
	return targetMetadata(path).kind == FileKind.file;
}

ulong pathSize(string path)
{
	return cast(ulong) targetMetadata(path).size;
}

private void setPathErrno(DWORD error)
{
	import core.stdc.errno : EACCES, EIO, ENOENT, errno;

	errno = isMissingPathError(error) ? ENOENT : error == ERROR_ACCESS_DENIED ? EACCES : EIO;
}

private DWORD inspect(string path, out PathMetadata metadata, out ulong creation)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
		return GetLastError();
	scope (exit) CloseHandle(handle);

	BY_HANDLE_FILE_INFORMATION info;
	if (!GetFileInformationByHandle(handle, &info))
		return GetLastError();
	FileAttributeTag tagged;
	if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) && !queryFileAttributeTag(handle, tagged))
		return GetLastError();
	auto identity = fileIdentity(handle, path);
	auto size = fileSize(info);
	metadata = PathMetadata(windowsFileKind(info.dwFileAttributes, tagged.tag), info.dwFileAttributes, 0,
		cast(long) size, identity.volume, identity.id[0], identity.id[1]);
	creation = (cast(ulong) info.ftCreationTime.dwHighDateTime << 32) | info.ftCreationTime.dwLowDateTime;
	return ERROR_SUCCESS;
}

int inspectPathNoFollow(string path, out PathMetadata metadata)
{
	ulong creation;
	auto error = inspect(path, metadata, creation);
	if (error == ERROR_SUCCESS)
		return 0;
	setPathErrno(error);
	return -1;
}

bool inspectPathWithBirthTime(string path, out BirthFileMetadata metadata)
{
	PathMetadata info;
	ulong creation;
	auto error = inspect(path, info, creation);
	if (isMissingPathError(error))
		return false;
	if (error != ERROR_SUCCESS)
		throw new FileException(path, error);
	enum ticksPerSecond = 10_000_000;
	enum unixEpoch = 11_644_473_600L;
	metadata = BirthFileMetadata(info.kind, cast(ulong) info.size, info.device, info.inode,
		cast(long) (creation / ticksPerSecond) - unixEpoch,
		cast(uint) (creation % ticksPerSecond) * 100, info.inodeHigh);
	return true;
}

bool canSearchDirectory(string path, out uint nativeError)
{
	auto handle = openPath(path, FILE_TRAVERSE, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
	{
		nativeError = GetLastError();
		setPathErrno(nativeError);
		return false;
	}
	CloseHandle(handle);
	return true;
}

bool readRegularFile(string path, out string text, scope Exception delegate(string) unreadable)
{
	if (GetFileAttributesW(path.toUTF16z) == INVALID_FILE_ATTRIBUTES)
	{
		auto error = GetLastError();
		if (isMissingPathError(error))
			return false;
		throw unreadable((new FileException(path, error)).msg);
	}
	return readRegularFileOnOpen(path, text, unreadable, false);
}

package(cydo) bool readEndpointRendezvous(string path, out string text, scope Exception delegate(string) unreadable)
{
	return readRegularFileOnOpen(path, text, unreadable, true);
}

private bool readRegularFileOnOpen(string path, out string text, scope Exception delegate(string) unreadable,
	bool allowMissingOnOpen)
{
	import std.array : appender;

	auto handle = openPath(path, GENERIC_READ);
	if (handle == INVALID_HANDLE_VALUE)
	{
		auto error = GetLastError();
		if (allowMissingOnOpen && (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND))
			return false;
		throw unreadable((new FileException(path, error)).msg);
	}
	scope (exit) CloseHandle(handle);

	BY_HANDLE_FILE_INFORMATION info;
	if (!GetFileInformationByHandle(handle, &info))
		throw unreadable((new FileException(path, GetLastError())).msg);
	if (GetFileType(handle) != FILE_TYPE_DISK || windowsFileKind(info.dwFileAttributes) != FileKind.file)
		throw unreadable("expected a regular file");

	auto contents = appender!string();
	char[8192] buffer;
	while (true)
	{
		DWORD count;
		if (!ReadFile(handle, buffer.ptr, buffer.length, &count, null))
			throw unreadable((new FileException(path, GetLastError())).msg);
		if (!count)
			break;
		contents.put(buffer[0 .. count]);
	}
	text = contents.data;
	return true;
}

package(cydo) struct PrivateSecurity
{
	SECURITY_DESCRIPTOR descriptor;
	SECURITY_ATTRIBUTES attributes;
	ulong[(TOKEN_USER.sizeof + SECURITY_MAX_SID_SIZE + 7) / 8] user;
	// One ACCESS_ALLOWED_ACE with room for a maximum-length SID.
	ulong[(ACL.sizeof + ACCESS_ALLOWED_ACE.SidStart.offsetof + SECURITY_MAX_SID_SIZE + 7) / 8] storage;

	PSID sid()
	{
		return (cast(TOKEN_USER*) user.ptr).User.Sid;
	}

	PACL dacl()
	{
		return cast(PACL) storage.ptr;
	}

	void initialize(bool directory)
	{
		HANDLE token;
		check(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token), "Open CyDo user token");
		scope (exit) CloseHandle(token);

		DWORD size;
		check(GetTokenInformation(token, TOKEN_INFORMATION_CLASS.TokenUser, user.ptr, user.sizeof, &size), "Read CyDo user SID");
		auto acl = dacl();
		check(InitializeAcl(acl, storage.sizeof, ACL_REVISION), "Initialize private ACL");
		uint inheritance = directory ? CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE : 0;
		check(AddAccessAllowedAceEx(acl, ACL_REVISION, inheritance, FILE_ALL_ACCESS, sid()),
			"Grant access to CyDo user");
		check(InitializeSecurityDescriptor(&descriptor, SECURITY_DESCRIPTOR_REVISION),
			"Initialize private security descriptor");
		check(SetSecurityDescriptorOwner(&descriptor, sid(), false), "Set private owner");
		check(SetSecurityDescriptorDacl(&descriptor, true, acl, false), "Set private DACL");
		check(SetSecurityDescriptorControl(&descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED),
			"Protect private DACL from inheritance");
		attributes = SECURITY_ATTRIBUTES(SECURITY_ATTRIBUTES.sizeof, &descriptor, false);
	}
}

private void check(BOOL result, string operation)
{
	if (!result)
		throw new FileException(operation, GetLastError());
}

package(cydo) bool hasPrivateSecurity(HANDLE handle, string path, bool directory)
{
	import core.sys.windows.accctrl : SE_OBJECT_TYPE;
	import core.sys.windows.aclapi : GetSecurityInfo;

	PrivateSecurity expected;
	expected.initialize(directory);
	PSID owner;
	PACL acl;
	PSECURITY_DESCRIPTOR descriptor;
	auto error = GetSecurityInfo(handle, SE_OBJECT_TYPE.SE_FILE_OBJECT,
		OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, null, &acl, null, &descriptor);
	if (error != ERROR_SUCCESS)
		throw new FileException(path, error);
	scope (exit) LocalFree(descriptor);

	SECURITY_DESCRIPTOR_CONTROL control;
	DWORD revision;
	check(GetSecurityDescriptorControl(descriptor, &control, &revision), path);
	if (!EqualSid(owner, expected.sid()) || !(control & SE_DACL_PROTECTED) || acl is null || acl.AceCount != 1)
		return false;

	void* actualAce;
	void* expectedAce;
	check(GetAce(acl, 0, &actualAce), path);
	check(GetAce(expected.dacl(), 0, &expectedAce), path);
	auto length = (cast(ACE_HEADER*) actualAce).AceSize;
	return length == (cast(ACE_HEADER*) expectedAce).AceSize
		&& (cast(ubyte*) actualAce)[0 .. length] == (cast(ubyte*) expectedAce)[0 .. length];
}

package(cydo) enum PrivateDirectory { missing, unsafe, valid }

package(cydo) PrivateDirectory inspectPrivateDirectory(string path)
{
	auto handle = openPath(path, FILE_READ_ATTRIBUTES | READ_CONTROL, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
	{
		auto error = GetLastError();
		if (isMissingPathError(error))
			return PrivateDirectory.missing;
		if (error == ERROR_ACCESS_DENIED)
			return PrivateDirectory.unsafe;
		throw new FileException(path, error);
	}
	scope (exit) CloseHandle(handle);

	FileAttributeTag tagged;
	check(queryFileAttributeTag(handle, tagged), path);
	return attributesAreDirectory(tagged.attributes) && !(tagged.attributes & FILE_ATTRIBUTE_REPARSE_POINT)
		&& hasPrivateSecurity(handle, path, true) ? PrivateDirectory.valid : PrivateDirectory.unsafe;
}

package(cydo) void createPrivateDirectory(string path)
{
	PrivateSecurity security;
	security.initialize(true);
	if (!CreateDirectoryW(path.toUTF16z, &security.attributes))
	{
		auto error = GetLastError();
		if (error != ERROR_ALREADY_EXISTS)
			throw new FileException(path, error);
	}
}

void makePrivateDirectory(string path)
{
	import core.sys.windows.accctrl : SE_OBJECT_TYPE;
	import core.sys.windows.aclapi : GetSecurityInfo, SetSecurityInfo;

	PrivateSecurity security;
	security.initialize(true);
	if (CreateDirectoryW(path.toUTF16z, &security.attributes))
		return;

	auto error = GetLastError();
	if (error != ERROR_ALREADY_EXISTS)
		throw new FileException(path, error);

	auto handle = openPath(path, FILE_READ_ATTRIBUTES | READ_CONTROL | WRITE_DAC, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);

	FileAttributeTag tagged;
	check(queryFileAttributeTag(handle, tagged), path);
	enforce(windowsFileKind(tagged.attributes, tagged.tag) == FileKind.directory,
		"Expected a private directory: " ~ path);

	PSID owner;
	PSECURITY_DESCRIPTOR descriptor;
	error = GetSecurityInfo(handle, SE_OBJECT_TYPE.SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION,
		&owner, null, null, null, &descriptor);
	if (error != ERROR_SUCCESS)
		throw new FileException(path, error);
	scope (exit) LocalFree(descriptor);
	enforce(EqualSid(owner, security.sid()) != 0, "Unexpected owner for " ~ path);
	error = SetSecurityInfo(handle, SE_OBJECT_TYPE.SE_FILE_OBJECT,
		DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, null, null, security.dacl(), null);
	if (error != ERROR_SUCCESS)
		throw new FileException(path, error);
}

private void writePrivateFile(string path, string content, string description)
{
	PrivateSecurity security;
	security.initialize(false);
	writeNewFile(path, content, description, &security.attributes);
}

private void writeNewFile(string path, string content, string description, SECURITY_ATTRIBUTES* security)
{
	auto name = path.toUTF16z;
	auto handle = CreateFileW(name, GENERIC_WRITE, 0, security, CREATE_NEW,
		FILE_ATTRIBUTE_NORMAL, null);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException("Create " ~ description ~ " " ~ path, GetLastError());
	scope (failure) DeleteFileW(name);
	scope (exit) CloseHandle(handle);

	while (content.length)
	{
		import std.algorithm : min;

		DWORD written;
		auto count = cast(DWORD) min(content.length, 64 * 1024);
		check(WriteFile(handle, content.ptr, count, &written, null), "Write " ~ description);
		content = content[written .. $];
	}
	check(FlushFileBuffers(handle), "Flush " ~ description);
}

void writeNewPrivateFile(string path, string content, string description)
{
	writePrivateFile(path, content, description);
}

void writePrivateFileAtomically(string path, string contents, string description)
{
	import std.path : dirName;
	makePrivateDirectory(dirName(path));
	replacePrivateFileAtomically(path, contents, description);
}

package(cydo) void replacePrivateFileAtomically(string path, string contents, string description)
{
	import std.uuid : randomUUID;

	auto temporary = path ~ "." ~ randomUUID().toString;
	writePrivateFile(temporary, contents, description);
	auto temporaryName = temporary.toUTF16z;
	scope (failure) DeleteFileW(temporaryName);
	check(MoveFileExW(temporaryName, path.toUTF16z, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH),
		"Replace " ~ description ~ " " ~ path);
}

void writeFileThroughLinksAtomically(string path, string contents, string description)
{
	import core.sys.windows.accctrl : SE_OBJECT_TYPE;
	import core.sys.windows.aclapi : GetSecurityInfo;
	import std.path : baseName, dirName;
	import std.uuid : randomUUID;

	PathMetadata metadata;
	ulong creation;
	auto error = inspect(path, metadata, creation);
	auto exists = error == ERROR_SUCCESS;
	string target;
	PSECURITY_DESCRIPTOR descriptor;
	scope (exit) if (descriptor !is null) LocalFree(descriptor);
	SECURITY_ATTRIBUTES security;
	if (exists)
	{
		target = realPath(path);
		error = inspect(target, metadata, creation);
		if (error != ERROR_SUCCESS)
			throw new FileException(target, error);
		enforce(metadata.kind == FileKind.file, "Expected a regular file: " ~ target);

		auto handle = openPath(target, READ_CONTROL);
		if (handle == INVALID_HANDLE_VALUE)
			throw new FileException(target, GetLastError());
		scope (exit) CloseHandle(handle);
		error = GetSecurityInfo(handle, SE_OBJECT_TYPE.SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
			null, null, null, null, &descriptor);
		if (error != ERROR_SUCCESS)
			throw new FileException(target, error);
		// Freeze the copied DACL so the staging file cannot inherit broader access.
		if (!SetSecurityDescriptorControl(descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED))
			throw new FileException(target, GetLastError());
		security = SECURITY_ATTRIBUTES(SECURITY_ATTRIBUTES.sizeof, descriptor, FALSE);
	}
	else
	{
		if (!isMissingPathError(error))
			throw new FileException(path, error);
		target = buildPath(realPath(dirName(path)), baseName(path));
	}

	auto temporary = target ~ "." ~ randomUUID().toString;
	writeNewFile(temporary, contents, description, exists ? &security : null);
	auto temporaryName = temporary.toUTF16z;
	auto targetName = target.toUTF16z;
	scope (failure) DeleteFileW(temporaryName);
	auto flags = MOVEFILE_WRITE_THROUGH | (exists ? MOVEFILE_REPLACE_EXISTING : 0);
	if (!MoveFileExW(temporaryName, targetName, flags))
		throw new FileException(target, GetLastError());
}

string readLink(string path)
{
	import core.sys.windows.winioctl : FSCTL_GET_REPARSE_POINT;

	auto handle = openPath(path, 0, FILE_FLAG_OPEN_REPARSE_POINT);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);

	align(4) wchar[MAXIMUM_REPARSE_DATA_BUFFER_SIZE / wchar.sizeof] buffer;
	DWORD size;
	check(DeviceIoControl(handle, FSCTL_GET_REPARSE_POINT, null, 0,
		buffer.ptr, buffer.sizeof, &size, null), "Read reparse point " ~ path);
	auto tag = *cast(DWORD*) buffer.ptr;
	uint pathOffset;
	switch (tag)
	{
	case IO_REPARSE_TAG_MOUNT_POINT:
		pathOffset = 8;
		break;
	case IO_REPARSE_TAG_SYMLINK:
		pathOffset = 10;
		break;
	default:
		throw new FileException(path, ERROR_NOT_SUPPORTED);
	}
	// Both representations carry byte offsets into their UTF-16 path buffer.
	auto usePrintName = buffer[7] != 0;
	auto field = usePrintName ? 6 : 4;
	auto nameOffset = pathOffset + buffer[field] / wchar.sizeof;
	auto nameLength = buffer[field + 1] / wchar.sizeof;
	enforce((nameOffset + nameLength) * wchar.sizeof <= size, "Invalid reparse point: " ~ path);
	auto name = buffer[nameOffset .. nameOffset + nameLength].toUTF8;
	return usePrintName ? name : ordinaryPath(name);
}

void symlink(string target, string link)
{
	import cydo.foundation.platform.path : existingPathAttributes;
	import std.path : absolutePath, dirName;

	auto resolvedTarget = absolutePath(target, dirName(absolutePath(link)));
	enum allowUnprivilegedCreate = 2;
	DWORD flags = allowUnprivilegedCreate | (attributesAreDirectory(existingPathAttributes(resolvedTarget)) ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0);
	check(cast(ubyte) CreateSymbolicLinkW(link.toUTF16z, target.toUTF16z, flags), "Create symbolic link " ~ link);
}
