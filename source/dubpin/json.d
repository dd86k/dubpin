/// dub.json parsing that keeps the byte position of every string.
module dubpin.json;

import std.ascii : isWhite;
import std.conv : text;
import std.json : JSONException, parseJSON;
import std.string : indexOf, startsWith;
import dubpin.recipe;

/// JSON value with source positions.
struct JNode
{
	/// Value type. Numbers, booleans, and null are all "scalar".
	enum Type
	{
		scalar,
		str,
		array,
		object,
	}

	Type type; /// Value type.
	size_t start; /// Offset of the string content (inside quotes), or of the value.
	size_t end; /// Offset past the string content, or past the value.
	string str; /// Decoded string, for str values.
	JMember[] members; /// Object members in source order.
	JNode[] items; /// Array items.

	/// Member value with the given key, or null.
	inout(JNode)* opBinaryRight(string op : "in")(string key) inout
	{
		inout(JMember) *m = member(key);
		return m ? &m.value : null;
	}

	/// Member with the given key, or null.
	inout(JMember)* member(string key) inout
	{
		foreach (ref inout(JMember) m; members)
			if (m.key == key) return &m;
		return null;
	}

	/// Offset past the value, closing quote included.
	size_t outerEnd() const
	{
		return type == Type.str ? end + 1 : end;
	}
}

/// Object member.
struct JMember
{
	string key; /// Decoded key.
	size_t start; /// Offset of the opening quote of the key.
	JNode value; /// Value.
}

/// Fill r.name and the dependencies from the JSON recipe in r.text.
void parseJsonRecipe(ref Recipe r)
{
	JParser p = JParser(r.text);
	JNode root = p.parseDocument();
	if (root.type != JNode.Type.object)
		throw new Exception(r.path ~ ": root is not an object");

	if (const(JNode) *jname = "name" in root)
		if (jname.type == JNode.Type.str) r.name = jname.str;

	collectPackage(root, r);
}

/// Collect dependencies of a package object, its configurations and inline subpackages.
private void collectPackage(ref const JNode pkg, ref Recipe r)
{
	collectDependencies(pkg, r);
	foreach (string key; ["configurations", "subPackages"])
	{
		const(JNode) *jlist = key in pkg;
		if (jlist is null || jlist.type != JNode.Type.array) continue;
		foreach (ref const JNode item; jlist.items)
		{
			if (item.type != JNode.Type.object) continue;
			if (key == "subPackages")
				collectPackage(item, r);
			else
				collectDependencies(item, r);
		}
	}
}

/// Collect registry and repository dependencies from "dependencies" members of obj.
private void collectDependencies(ref const JNode obj, ref Recipe r)
{
	foreach (ref const JMember m; obj.members)
	{
		if (m.key != "dependencies" && m.key.startsWith("dependencies-") == false) continue;
		if (m.value.type != JNode.Type.object) continue;

		foreach (ref const JMember dep; m.value.members)
		{
			const(JNode) *ver, repo;
			switch (dep.value.type)
			{
			case JNode.Type.str:
				ver = &dep.value;
				break;
			case JNode.Type.object:
				if ("path" in dep.value) continue;
				repo = "repository" in dep.value;
				if (repo && repo.type != JNode.Type.str) continue;
				ver = "version" in dep.value;
				if (ver is null || ver.type != JNode.Type.str) continue;
				break;
			default:
				continue;
			}
			Dependency d = Dependency(dep.key, ver.str, ver.start, ver.end);
			d.bare = dep.value.type == JNode.Type.str;
			if (d.bare == false) d.attribute = dep.value.member("version").start;
			if (repo)
			{
				RepoDependency rd = RepoDependency(d, repo.str, removalSpan(dep.value, "repository"));
				if (dep.value.members.length == 2)
					rd.object = Span(dep.value.start, dep.value.end);
				r.repositories ~= rd;
			}
			else
				r.dependencies ~= d;
		}
	}
}

/// Text to remove to drop a member and one comma from an object with other members.
private Span removalSpan(ref const JNode obj, string key)
{
	foreach (size_t i, ref const JMember m; obj.members)
	{
		if (m.key != key) continue;
		if (i + 1 < obj.members.length)
			return Span(m.start, obj.members[i + 1].start);
		return Span(obj.members[i - 1].value.outerEnd, m.value.outerEnd);
	}
	assert(0, "member not found");
}

/// Recursive descent JSON parser over a string.
private struct JParser
{
	string s; /// Input.
	size_t i; /// Current offset.

	/// Parse a whole document, rejecting trailing content.
	JNode parseDocument()
	{
		JNode n = parseValue();
		skipWhite();
		if (i < s.length) fail("trailing content");
		return n;
	}

	/// Throw an error with the current line and column.
	noreturn fail(string msg)
	{
		size_t line = 1, col = 1;
		foreach (char c; s[0 .. i < s.length ? i : s.length])
		{
			if (c == '\n') { ++line; col = 1; }
			else ++col;
		}
		throw new Exception(text("JSON ", line, ":", col, ": ", msg));
	}

	/// Skip whitespace and a leading UTF-8 BOM.
	void skipWhite()
	{
		if (i == 0 && s.startsWith("\xEF\xBB\xBF")) i = 3;
		while (i < s.length && isWhite(s[i])) ++i;
	}

	/// Parse any value.
	JNode parseValue()
	{
		skipWhite();
		if (i >= s.length) fail("unexpected end of input");
		switch (s[i])
		{
		case '{': return parseObject();
		case '[': return parseArray();
		case '"': return parseString();
		default: return parseScalar();
		}
	}

	/// Parse an object.
	JNode parseObject()
	{
		JNode n = JNode(JNode.Type.object, i);
		++i;
		skipWhite();
		if (i < s.length && s[i] == '}')
		{
			n.end = ++i;
			return n;
		}
		for (;;)
		{
			skipWhite();
			if (i >= s.length || s[i] != '"') fail("expected key");
			JNode key = parseString();
			skipWhite();
			if (i >= s.length || s[i] != ':') fail("expected ':'");
			++i;
			n.members ~= JMember(key.str, key.start - 1, parseValue());
			skipWhite();
			if (i >= s.length) fail("unterminated object");
			if (s[i] == ',') { ++i; continue; }
			if (s[i] == '}') { n.end = ++i; return n; }
			fail("expected ',' or '}'");
		}
	}

	/// Parse an array.
	JNode parseArray()
	{
		JNode n = JNode(JNode.Type.array, i);
		++i;
		skipWhite();
		if (i < s.length && s[i] == ']')
		{
			n.end = ++i;
			return n;
		}
		for (;;)
		{
			n.items ~= parseValue();
			skipWhite();
			if (i >= s.length) fail("unterminated array");
			if (s[i] == ',') { ++i; continue; }
			if (s[i] == ']') { n.end = ++i; return n; }
			fail("expected ',' or ']'");
		}
	}

	/// Parse a string. The span covers the raw content between the quotes.
	JNode parseString()
	{
		size_t open = i++;
		bool escaped;
		while (i < s.length && s[i] != '"')
		{
			if (s[i] == '\\') { escaped = true; ++i; }
			++i;
		}
		if (i >= s.length) fail("unterminated string");

		JNode n = JNode(JNode.Type.str, open + 1, i);
		string raw = s[open .. ++i];
		if (escaped)
		{
			try n.str = parseJSON(raw).str;
			catch (JSONException e) fail(e.msg);
		}
		else
			n.str = raw[1 .. $ - 1];
		return n;
	}

	/// Parse a number, boolean, or null.
	JNode parseScalar()
	{
		size_t start = i;
		while (i < s.length && s[i] != ',' && s[i] != '}' && s[i] != ']' && isWhite(s[i]) == false)
			++i;
		string tok = s[start .. i];
		if (tok.length == 0) fail("expected value");
		try
		{
			// Strict check through Phobos, the value itself is not needed
			cast(void)parseJSON(tok);
		}
		catch (JSONException)
			fail("invalid value '" ~ tok ~ "'");
		return JNode(JNode.Type.scalar, start, i);
	}
}

unittest
{
	Recipe r;
	r.path = "dub.json";
	r.text = `{
	"name": "demo",
	"dependencies": {
		"a": "~>1.0.0",
		"b": { "version": "1.2.3", "optional": true },
		"c": { "path": "../c" },
		"d": { "repository": "git+https://x/d.git", "version": "abc" },
		"escaped": "*"
	},
	"configurations": [
		{ "name": "x", "dependencies": { "e": ">=0.1.0" } }
	],
	"subPackages": [
		"./sub/",
		{ "name": "inl", "dependencies": { "demo:core": "*", "f": "~>2" } }
	],
	"x": [1, -2.5e3, true, null]
}`;
	parseJsonRecipe(r);
	assert(r.name == "demo");
	string[] names;
	foreach (d; r.dependencies) names ~= d.name;
	assert(names == ["a", "b", "escaped", "e", "demo:core", "f"]);
	assert(r.repositories.length == 1);
	assert(r.repositories[0].name == "d");
	assert(r.repositories[0].repository == "git+https://x/d.git");
	assert(r.text[r.repositories[0].start .. r.repositories[0].end] == "abc");
	assert(r.text[r.dependencies[0].start .. r.dependencies[0].end] == "~>1.0.0");
	assert(r.text[r.dependencies[1].start .. r.dependencies[1].end] == "1.2.3");

	Edit[] e = [Edit(r.dependencies[0].start, r.dependencies[0].end, "==1.0.4")];
	assert(applyEdits(r.text, e).indexOf(`"a": "==1.0.4",`) > 0);
}

unittest
{
	import std.exception : assertThrown;
	JParser p = JParser(`{"a": }`);
	assertThrown(p.parseDocument());
	p = JParser(`{"a": 1} x`);
	assertThrown(p.parseDocument());
}
