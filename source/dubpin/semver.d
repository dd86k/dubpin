/// Semantic versions and DUB version constraints.
module dubpin.semver;

import std.algorithm.comparison : cmp;
import std.array : split;
import std.ascii : isDigit;
import std.conv : ConvException, to;
import std.string : indexOf, strip;
import std.typecons : Nullable, nullable;

/// Parsed semantic version. Build metadata is kept for output but ignored when comparing.
struct SemVer
{
	uint major; /// Major number.
	uint minor; /// Minor number.
	uint patch; /// Patch number.
	string pre; /// Pre-release identifiers without the leading dash, or null.
	string text; /// Version as written.

	/// True if this is a pre-release version.
	bool prerelease() const
	{
		return pre.length > 0;
	}

	/// Compare by precedence (SemVer 2.0.0 section 11).
	int opCmp(const SemVer o) const
	{
		if (major != o.major) return major < o.major ? -1 : 1;
		if (minor != o.minor) return minor < o.minor ? -1 : 1;
		if (patch != o.patch) return patch < o.patch ? -1 : 1;
		if (pre == o.pre) return 0;
		// A release has higher precedence than its pre-releases
		if (pre.length == 0) return 1;
		if (o.pre.length == 0) return -1;

		string[] a = pre.split('.');
		string[] b = o.pre.split('.');
		for (size_t i; i < a.length && i < b.length; ++i)
		{
			int r = comparePreId(a[i], b[i]);
			if (r) return r;
		}
		return a.length < b.length ? -1 : a.length > b.length;
	}

	/// Equal by precedence.
	bool opEquals(const SemVer o) const
	{
		return opCmp(o) == 0;
	}

	/// Hash matching opEquals.
	size_t toHash() const nothrow @safe
	{
		return hashOf(pre, hashOf(major, hashOf(minor, hashOf(patch))));
	}

	/// Version as written.
	string toString() const
	{
		return text;
	}
}

/// Compare two pre-release identifiers. Numeric ones sort below alphanumeric ones.
private int comparePreId(string a, string b)
{
	bool na = isNumeric(a), nb = isNumeric(b);
	if (na && nb)
	{
		if (a.length != b.length) return a.length < b.length ? -1 : 1;
		return cmp(a, b);
	}
	if (na) return -1;
	if (nb) return 1;
	return cmp(a, b);
}

/// True if s is a non-empty string of ASCII digits.
private bool isNumeric(string s)
{
	if (s.length == 0) return false;
	foreach (char c; s)
		if (isDigit(c) == false) return false;
	return true;
}

/// Parse a full "X.Y.Z[-pre][+build]" version, or null if s is not one.
Nullable!SemVer parseSemVer(string s)
{
	return parseVersionImpl(s, false);
}

/// Parse a version where minor and patch may be missing ("1", "1.2"), or null.
private Nullable!SemVer parseVersionImpl(string s, bool partial)
{
	SemVer v;
	v.text = s;

	string core = s;
	ptrdiff_t plus = core.indexOf('+');
	if (plus >= 0) core = core[0 .. plus];
	ptrdiff_t dash = core.indexOf('-');
	if (dash >= 0)
	{
		v.pre = core[dash + 1 .. $];
		core = core[0 .. dash];
		if (v.pre.length == 0) return Nullable!SemVer.init;
	}

	string[] parts = core.split('.');
	if (parts.length == 0 || parts.length > 3) return Nullable!SemVer.init;
	if (parts.length < 3 && partial == false) return Nullable!SemVer.init;

	uint[3] nums;
	foreach (i, string p; parts)
	{
		if (isNumeric(p) == false) return Nullable!SemVer.init;
		try nums[i] = p.to!uint;
		catch (ConvException) return Nullable!SemVer.init;
	}
	v.major = nums[0];
	v.minor = nums[1];
	v.patch = nums[2];
	return nullable(v);
}

/// Base version of a constraint ("~>1.2", "==1.2.3", ">=1.0.0 <2.0.0"), or null for "*" and branches.
Nullable!SemVer constraintBase(string constraint)
{
	string s = constraint.strip;
	if (s.length == 0 || s[0] == '*' || s[0] == '~' && (s.length < 2 || s[1] != '>'))
		return Nullable!SemVer.init;

	foreach (string op; ["~>", "==", ">=", "<=", "^", "=", ">", "<"])
	{
		if (s.length >= op.length && s[0 .. op.length] == op)
		{
			s = s[op.length .. $].strip;
			break;
		}
	}

	ptrdiff_t sp = s.indexOf(' ');
	if (sp >= 0) s = s[0 .. sp];
	return parseVersionImpl(s, true);
}

/// True if v is in the same release series as base: same major, or same minor below 1.0.0.
bool compatible(const SemVer base, const SemVer v)
{
	if (base.major != v.major) return false;
	return base.major > 0 || base.minor == v.minor;
}

/// Newest version in an ascending list, including pre-releases if pre is set and
/// only those compatible with series if not null, or null if none.
Nullable!SemVer latestVersion(const(SemVer)[] list, bool pre, const(SemVer) *series = null)
{
	foreach_reverse (ref const SemVer v; list)
	{
		if (pre == false && v.prerelease) continue;
		if (series && compatible(*series, v) == false) continue;
		return nullable(cast(SemVer)v);
	}
	return Nullable!SemVer.init;
}

/// True if constraint is an exact pin ("==X.Y.Z" or bare "X.Y.Z").
bool isPinned(string constraint)
{
	string s = constraint.strip;
	if (s.length >= 2 && s[0 .. 2] == "==") s = s[2 .. $].strip;
	return parseSemVer(s).isNull == false;
}

unittest
{
	assert(parseSemVer("1.2.3").get.patch == 3);
	assert(parseSemVer("1.2").isNull);
	assert(parseSemVer("~master").isNull);
	assert(parseSemVer("1.0.0-alpha").get < parseSemVer("1.0.0").get);
	assert(parseSemVer("1.0.0-alpha.1").get < parseSemVer("1.0.0-alpha.beta").get);
	assert(parseSemVer("1.0.0-beta.2").get < parseSemVer("1.0.0-beta.11").get);
	assert(parseSemVer("1.0.0-alpha").get < parseSemVer("1.0.0-alpha.1").get);
	assert(parseSemVer("0.10.0").get > parseSemVer("0.9.9").get);
	assert(parseSemVer("1.0.0+a").get == parseSemVer("1.0.0+b").get);

	assert(constraintBase("~>0.9").get.minor == 9);
	assert(constraintBase("==1.2.3").get.patch == 3);
	assert(constraintBase(">=1.0.0 <2.0.0").get.major == 1);
	assert(constraintBase("*").isNull);
	assert(constraintBase("~master").isNull);

	assert(compatible(parseSemVer("1.2.0").get, parseSemVer("1.9.0").get));
	assert(compatible(parseSemVer("1.2.0").get, parseSemVer("2.0.0").get) == false);
	assert(compatible(parseSemVer("0.9.0").get, parseSemVer("0.9.5").get));
	assert(compatible(parseSemVer("0.9.0").get, parseSemVer("0.10.0").get) == false);

	assert(isPinned("==1.2.3"));
	assert(isPinned("1.2.3"));
	assert(isPinned("~>1.2.3") == false);
}
