/// DUB recipe loading and in-place editing of dependency versions.
///
/// Recipes are never re-serialized. Parsers record the byte span of each
/// version string so edits keep the original formatting and comments.
module dubpin.recipe;

import std.algorithm.sorting : sort;
import std.array : appender, Appender;
import std.file : exists, isDir, readText;
import std.path : baseName, buildNormalizedPath, buildPath, extension;
import std.string : indexOf;

/// Dependency with a version found in a recipe.
struct Dependency
{
	string name; /// Package name, may include ":subpackage".
	string constraint; /// Version constraint as written.
	size_t start; /// Offset of the constraint text in the recipe (inside quotes).
	size_t end; /// Offset past the constraint text.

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
