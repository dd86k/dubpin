/// DUB recipe loading and in-place editing of dependency versions.
///
/// Recipes are never re-serialized. Parsers record the byte span of each
/// version string so edits keep the original formatting and comments.
module dubpin.recipe;

import std.algorithm.sorting : sort;
import std.array : appender, Appender;
import std.ascii : isWhite;
import std.file : exists, isDir, readText;
import std.path : baseName, buildNormalizedPath, buildPath, extension;
import std.string : indexOf;

/// Range of text in a recipe.
struct Span
{
	size_t start; /// Offset of the first byte.
	size_t end; /// Offset past the last byte.
}

/// Dependency with a version found in a recipe.
struct Dependency
{
	string name; /// Package name, may include ":subpackage".
	string constraint; /// Version constraint as written.
	size_t start; /// Offset of the constraint text in the recipe (inside quotes).
	size_t end; /// Offset past the constraint text.
	size_t attribute; /// Offset of the version attribute or member, unused if bare.
	bool bare; /// True for JSON members in the short form ("name": "version").

	/// Registry package name, without the subpackage part.
	string root() const
	{
		ptrdiff_t i = name.indexOf(':');
		return i >= 0 ? name[0 .. i] : name;
	}

	/// True if this refers to a subpackage of the recipe itself.
	bool isLocal(string recipeName) const
	{
		return name.length && name[0] == ':' || root == recipeName;
	}
}

/// Dependency fetched from a repository, with a commit hash as its constraint.
struct RepoDependency
{
	Dependency base; /// Name and version.
	string repository; /// Repository as written ("git+https://...").
	Span removal; /// Text to remove to drop the repository attribute.
	Span object; /// JSON object holding only a version and repository, or empty.
	alias base this;
}

/// Recipe file format.
enum Format
{
	sdl, /// dub.sdl
	json, /// dub.json or package.json
}

/// Loaded recipe with its dependencies, path ones excluded.
struct Recipe
{
	string path; /// File path.
	Format format; /// File format.
	string text; /// Original file content.
	string name; /// Package name, or null if missing.
	Dependency[] dependencies; /// Registry dependencies in file order.
	RepoDependency[] repositories; /// Repository dependencies in file order.
}

/// Replacement of a dependency's constraint text.
struct Edit
{
	size_t start; /// Offset of the replaced text.
	size_t end; /// Offset past the replaced text.
	string text; /// New text.
}

/// Recipe file in dir, following DUB's lookup order, or null.
string findRecipe(string dir)
{
	foreach (string name; ["dub.json", "dub.sdl", "package.json"])
	{
		string p = buildPath(dir, name);
		if (exists(p)) return p;
	}
	return null;
}

/// Load and parse the recipe at path, which may be a file or a project directory.
Recipe loadRecipe(string path)
{
	if (isDir(path))
	{
		string p = findRecipe(path);
		if (p is null)
			throw new Exception("No dub.json, dub.sdl, or package.json in " ~ path);
		path = p;
	}
	path = buildNormalizedPath(path);

	Recipe r;
	r.path = path;
	r.text = readText(path);
	switch (extension(path))
	{
	case ".sdl":
		import dubpin.sdl : parseSdlRecipe;
		r.format = Format.sdl;
		parseSdlRecipe(r);
		break;
	case ".json":
		import dubpin.json : parseJsonRecipe;
		r.format = Format.json;
		parseJsonRecipe(r);
		break;
	default:
		throw new Exception("Unknown recipe format: " ~ baseName(path));
	}
	return r;
}

/// Edits turning a version dependency of r into a repository one at commit hash.
Edit[] toRepositoryEdits(ref const Recipe r, ref const Dependency dep, string repository, string hash)
{
	if (dep.bare)
		return [Edit(dep.start - 1, dep.end + 1,
			`{ "repository": "` ~ repository ~ `", "version": "` ~ hash ~ `" }`)];

	string attribute;
	final switch (r.format)
	{
	case Format.sdl:
		attribute = `repository="` ~ repository ~ `" `;
		break;
	case Format.json:
		// Repeat the blanks before "version" to keep one member per line
		size_t blank = dep.attribute;
		while (blank > 0 && isWhite(r.text[blank - 1])) --blank;
		string blanks = r.text[blank .. dep.attribute];
		attribute = `"repository": "` ~ repository ~ `",` ~ (blanks.length ? blanks : " ");
		break;
	}
	return [
		Edit(dep.attribute, dep.attribute, attribute),
		Edit(dep.start, dep.end, hash),
	];
}

/// Edits turning a repository dependency into a version one.
Edit[] toVersionEdits(ref const RepoDependency dep, string constraint)
{
	if (dep.object.end)
		return [Edit(dep.object.start, dep.object.end, `"` ~ constraint ~ `"`)];
	return [
		Edit(dep.removal.start, dep.removal.end, null),
		Edit(dep.start, dep.end, constraint),
	];
}

/// Text with edits applied. Edits must not overlap.
string applyEdits(string text, Edit[] edits)
{
	edits.sort!((a, b) => a.start < b.start);
	Appender!string o = appender!string;
	o.reserve(text.length + 16 * edits.length);
	size_t pos;
	foreach (ref const Edit e; edits)
	{
		assert(e.start >= pos, "overlapping edits");
		o ~= text[pos .. e.start];
		o ~= e.text;
		pos = e.end;
	}
	o ~= text[pos .. $];
	return o[];
}

unittest
{
	Edit[] e = [Edit(8, 11, "XYZ"), Edit(0, 1, "ab")];
	assert(applyEdits("0123456789ABC", e) == "ab1234567XYZBC");

	Dependency d;
	d.name = "vibe-d:http";
	assert(d.root == "vibe-d");
	assert(d.isLocal("vibe-d"));
	assert(d.isLocal("x") == false);
	d.name = ":sub";
	assert(d.isLocal("x"));
}

unittest
{
	import dubpin.json : parseJsonRecipe;
	import dubpin.sdl : parseSdlRecipe;

	/// Parse text and convert its only dependency.
	string convert(Format format, string text)
	{
		Recipe r;
		r.format = format;
		r.text = text;
		final switch (format)
		{
		case Format.sdl: parseSdlRecipe(r); break;
		case Format.json: parseJsonRecipe(r); break;
		}
		if (r.repositories.length) return applyEdits(text, toVersionEdits(r.repositories[0], "==1.0.0"));
		return applyEdits(text, toRepositoryEdits(r, r.dependencies[0], "git+u", "abc"));
	}

	// Both directions
	string[2][] sdl = [
		[`dependency "a" version="==1.0.0" // x`, `dependency "a" repository="git+u" version="abc" // x`],
		[`dependency "a" optional=true version="==1.0.0"`,
			`dependency "a" optional=true repository="git+u" version="abc"`],
	];
	foreach (string[2] c; sdl)
	{
		assert(convert(Format.sdl, c[0]) == c[1]);
		assert(convert(Format.sdl, c[1]) == c[0]);
	}
	string[2][] json = [
		[`{"dependencies":{"a": "==1.0.0"}}`,
			`{"dependencies":{"a": { "repository": "git+u", "version": "abc" }}}`],
		[`{"dependencies":{"a": {"optional":true, "version":"==1.0.0"}}}`,
			`{"dependencies":{"a": {"optional":true, "repository": "git+u", "version":"abc"}}}`],
		["{\"dependencies\":{\"a\": {\n\t\"version\": \"==1.0.0\",\n\t\"optional\": true\n}}}",
			"{\"dependencies\":{\"a\": {\n\t\"repository\": \"git+u\",\n\t\"version\": \"abc\",\n\t\"optional\": true\n}}}"],
	];
	foreach (string[2] c; json)
	{
		assert(convert(Format.json, c[0]) == c[1]);
		assert(convert(Format.json, c[1]) == c[0]);
	}

	// Repository last, one way
	assert(convert(Format.sdl, "dependency \"a\" version=\"abc\" \\\n\trepository=\"git+u\"\nx 1") ==
		"dependency \"a\" version=\"==1.0.0\"\nx 1");
	assert(convert(Format.sdl, `dependency "a" version="abc" /* c */ repository="git+u"`) ==
		`dependency "a" version="==1.0.0" /* c */`);
	assert(convert(Format.json, `{"dependencies":{"a": {"optional":true, "version":"abc", "repository":"git+u"}}}`) ==
		`{"dependencies":{"a": {"optional":true, "version":"==1.0.0"}}}`);
}
