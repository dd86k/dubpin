/// dub.sdl scanning for dependency tags.
///
/// Only the subset of SDLang needed to find tags, string values, and
/// attributes is tokenized. Other literals are kept as opaque tokens.
module dubpin.sdl;

import std.ascii : isWhite;
import std.conv : text;
import std.string : startsWith;
import dubpin.recipe;

/// Fill r.name and the dependencies from the SDLang recipe in r.text.
void parseSdlRecipe(ref Recipe r)
{
	Lexer lex = Lexer(r.text);
	Token[] tag;
	int depth;

	for (;;)
	{
		Token t = lex.next();
		final switch (t.kind)
		{
		case Kind.ident, Kind.str, Kind.other, Kind.equals:
			tag ~= t;
			break;
		case Kind.open:
			handleTag(r, tag, depth);
			tag.length = 0;
			++depth;
			break;
		case Kind.close:
			handleTag(r, tag, depth);
			tag.length = 0;
			if (--depth < 0) lex.fail("unbalanced '}'");
			break;
		case Kind.end, Kind.eof:
			handleTag(r, tag, depth);
			tag.length = 0;
			if (t.kind == Kind.eof)
			{
				if (depth) lex.fail("missing '}'");
				return;
			}
			break;
		}
	}
}

/// Record the package name or a dependency from one tag's tokens.
private void handleTag(ref Recipe r, Token[] tag, int depth)
{
	if (tag.length < 2 || tag[0].kind != Kind.ident || tag[1].kind != Kind.str) return;

	switch (tag[0].value)
	{
	case "name":
		if (depth == 0) r.name = tag[1].value;
		return;
	case "dependency":
		break;
	default:
		return;
	}

	Dependency d;
	d.name = tag[1].value;
	string repository;
	Span removal;
	bool hasVersion, hasRepository;
	for (size_t i = 2; i + 2 < tag.length; ++i)
	{
		if (tag[i].kind != Kind.ident || tag[i + 1].kind != Kind.equals) continue;
		Token val = tag[i + 2];
		switch (tag[i].value)
		{
		case "path":
			return;
		case "repository":
			if (val.kind != Kind.str) return;
			repository = val.value;
			removal = Span(blankStart(r.text, tag[i - 1], tag[i].start), val.end + 1);
			hasRepository = true;
			break;
		case "version":
			if (val.kind != Kind.str) return;
			d.constraint = val.value;
			d.start = val.start;
			d.end = val.end;
			d.attribute = tag[i].start;
			hasVersion = true;
			break;
		default:
		}
		i += 2;
	}
	if (hasVersion == false) return;
	if (hasRepository)
		r.repositories ~= RepoDependency(d, repository, removal);
	else
		r.dependencies ~= d;
}

/// Offset of the blanks and line continuations between prev and pos.
private size_t blankStart(string s, Token prev, size_t pos)
{
	size_t prevEnd = prev.kind == Kind.str ? prev.end + 1 : prev.end;
	size_t start = pos;
	while (start > prevEnd && (isWhite(s[start - 1]) || s[start - 1] == '\\')) --start;
	if (start == prevEnd) return start;

	// A comment is in the way, stay on its line
	start = pos;
	while (s[start - 1] == ' ' || s[start - 1] == '\t') --start;
	return start;
}

/// Token kind.
private enum Kind
{
	ident, /// Tag or attribute name.
	str, /// String literal.
	other, /// Number, boolean, date, or other literal.
	equals, /// '='
	open, /// '{'
	close, /// '}'
	end, /// Newline or ';'
	eof, /// End of input.
}

/// Lexer token.
private struct Token
{
	Kind kind; /// Kind.
	size_t start; /// Offset of the value (inside quotes for strings).
	size_t end; /// Offset past the value.
	string value; /// Decoded string or raw token text.
}

/// SDLang tokenizer.
private struct Lexer
{
	string s; /// Input.
	size_t i; /// Current offset.

	/// Throw an error with the current line and column.
	noreturn fail(string msg)
	{
		size_t line = 1, col = 1;
		foreach (char c; s[0 .. i < s.length ? i : s.length])
		{
			if (c == '\n') { ++line; col = 1; }
			else ++col;
		}
		throw new Exception(text("SDL ", line, ":", col, ": ", msg));
	}

	/// Next token, skipping blanks, comments, and line continuations.
	Token next()
	{
		for (;;)
		{
			if (i >= s.length) return Token(Kind.eof, i, i);
			char c = s[i];
			switch (c)
			{
			case ' ', '\t', '\r', '\f', '\v':
				++i;
				continue;
			case '\n', ';':
				++i;
				return Token(Kind.end, i - 1, i);
			case '\\':
				// Line continuation
				++i;
				while (i < s.length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r')) ++i;
				if (i < s.length && s[i] == '\n') ++i;
				continue;
			case '#':
				skipLine();
				continue;
			case '/':
				if (s[i .. $].startsWith("//")) { skipLine(); continue; }
				if (s[i .. $].startsWith("/*")) { skipBlock(); continue; }
				goto default;
			case '-':
				if (s[i .. $].startsWith("--")) { skipLine(); continue; }
				goto default;
			case '=':
				++i;
				return Token(Kind.equals, i - 1, i);
			case '{':
				++i;
				return Token(Kind.open, i - 1, i);
			case '}':
				++i;
				return Token(Kind.close, i - 1, i);
			case '"':
				return quoted();
			case '`':
				return raw();
			default:
				return word();
			}
		}
		assert(0);
	}

	/// Skip to the end of the line, leaving the newline.
	void skipLine()
	{
		while (i < s.length && s[i] != '\n') ++i;
	}

	/// Skip a block comment.
	void skipBlock()
	{
		size_t start = i;
		i += 2;
		while (i + 1 < s.length && (s[i] != '*' || s[i + 1] != '/')) ++i;
		if (i + 1 >= s.length)
		{
			i = start;
			fail("unterminated comment");
		}
		i += 2;
	}

	/// Double-quoted string with escapes.
	Token quoted()
	{
		size_t open = i++;
		char[] buf;
		while (i < s.length && s[i] != '"')
		{
			char c = s[i++];
			if (c == '\n')
			{
				i = open;
				fail("newline in string");
			}
			if (c != '\\')
			{
				buf ~= c;
				continue;
			}
			if (i >= s.length) break;
			char e = s[i++];
			switch (e)
			{
			case 'n': buf ~= '\n'; break;
			case 't': buf ~= '\t'; break;
			case 'r': buf ~= '\r'; break;
			case '\r', '\n':
				// Escaped newline continues the string, leading blanks dropped
				if (e == '\r' && i < s.length && s[i] == '\n') ++i;
				while (i < s.length && (s[i] == ' ' || s[i] == '\t')) ++i;
				break;
			default: buf ~= e;
			}
		}
		if (i >= s.length)
		{
			i = open;
			fail("unterminated string");
		}
		++i;
		return Token(Kind.str, open + 1, i - 1, buf.idup);
	}

	/// Backtick raw string.
	Token raw()
	{
		size_t open = i++;
		while (i < s.length && s[i] != '`') ++i;
		if (i >= s.length)
		{
			i = open;
			fail("unterminated raw string");
		}
		++i;
		return Token(Kind.str, open + 1, i - 1, s[open + 1 .. i - 1]);
	}

	/// Identifier or other bare literal.
	Token word()
	{
		import std.ascii : isAlpha;
		size_t start = i;
		while (i < s.length)
		{
			char c = s[i];
			if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ';' || c == '=' ||
				c == '{' || c == '}' || c == '"' || c == '`')
				break;
			++i;
		}
		string w = s[start .. i];
		bool ident = isAlpha(w[0]) || w[0] == '_' || w[0] >= 0x80;
		if (w == "true" || w == "false" || w == "on" || w == "off" || w == "null")
			ident = false;
		return Token(ident ? Kind.ident : Kind.other, start, i, w);
	}
}

unittest
{
	Recipe r;
	r.path = "dub.sdl";
	r.text = `name "demo" // comment
description "x; y"
dependency "a" version="~>1.0.0"
dependency "b" version="1.2.3" optional=true
dependency "c" path="../c"
dependency "d" repository="git+https://x/d.git" version="abc"
/* dependency "commented" version="1.0.0" */
# dependency "hash" version="1.0.0"
-- dependency "dash" version="1.0.0"
dependency "e" \
	version=">=0.1.0"; dependency "f" version=` ~ "`~>2.0.0`" ~ `
configuration "x" {
	dependency "g" version="==0.0.1" platform="posix"
}
subPackage {
	name "inner"
	dependency "demo:core" version="*"
}
`;
	parseSdlRecipe(r);
	assert(r.name == "demo");
	string[] names;
	foreach (d; r.dependencies) names ~= d.name;
	assert(names == ["a", "b", "e", "f", "g", "demo:core"], text(names));
	assert(r.repositories.length == 1);
	assert(r.repositories[0].name == "d");
	assert(r.repositories[0].repository == "git+https://x/d.git");
	assert(r.text[r.repositories[0].start .. r.repositories[0].end] == "abc");
	foreach (d; r.dependencies)
		assert(r.text[d.start .. d.end] == d.constraint);

	Edit[] e = [Edit(r.dependencies[0].start, r.dependencies[0].end, "==1.0.4")];
	string o = applyEdits(r.text, e);
	assert(o.startsWith(`name "demo" // comment
description "x; y"
dependency "a" version="==1.0.4"
`));
}

unittest
{
	import std.exception : assertThrown;
	Recipe r;
	r.text = `configuration "x" {`;
	assertThrown(parseSdlRecipe(r));
	r.text = `name "x`;
	assertThrown(parseSdlRecipe(r));
}
