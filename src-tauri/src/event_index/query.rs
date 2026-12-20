//! Turns what the user typed into an FTS5 `MATCH` expression plus `LIKE`
//! patterns, without ever letting the text be read as FTS5 query syntax.
//!
//! Every piece goes into the FTS5 expression as a double-quoted string, so
//! `AND`, `NEAR(`, `col:` or a stray `"` typed by the user are searched for,
//! not obeyed. What the tokenizer cannot index falls back to a `LIKE` on the
//! stored body:
//!
//! | Tokenizer        | Piece                       | Becomes                       |
//! |------------------|-----------------------------|-------------------------------|
//! | words / stemmed  | `hello`                     | `"hello"*` (word prefix)      |
//! | words / stemmed  | `"good morning"`            | `"good morning"*` (phrase)    |
//! | words / stemmed  | `🎉`, `?!` (no letter/digit) | `LIKE '%🎉%'`                 |
//! | ngram (trigram)  | 3+ characters               | `"東京タワー"` (substring)     |
//! | ngram (trigram)  | 1-2 characters              | `LIKE '%東京%'`               |
//!
//! The trigram tokenizer cannot match anything shorter than three characters
//! through the index, and most CJK words are one or two, so those go to `LIKE`.
//! unicode61 drops symbols and emoji as separators, so a piece made only of
//! them would match nothing through the index either.

use super::store::Tokenizer;

/// The shortest piece the trigram tokenizer can look up.
const TRIGRAM_MIN_CHARS: usize = 3;

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Query {
    /// The `MATCH` expression, when any piece can use the index.
    pub fts: Option<String>,
    /// `LIKE` patterns (escaped with `\`), all of which must match.
    pub likes: Vec<String>,
    /// The pieces as typed, lower-cased, for highlighting in the results.
    pub highlights: Vec<String>,
}

impl Query {
    pub fn is_empty(&self) -> bool {
        self.fts.is_none() && self.likes.is_empty()
    }
}

/// Splits on whitespace, keeping `"quoted phrases"` together. An unclosed
/// quote runs to the end of the input, which is what someone typing a phrase
/// as-you-type has on screen.
fn pieces(term: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut quoted = false;

    let flush = |current: &mut String, out: &mut Vec<String>| {
        let piece = current.split_whitespace().collect::<Vec<_>>().join(" ");
        if !piece.is_empty() {
            out.push(piece);
        }
        current.clear();
    };

    for ch in term.chars() {
        if ch == '"' {
            flush(&mut current, &mut out);
            quoted = !quoted;
            continue;
        }

        if ch.is_whitespace() && !quoted {
            flush(&mut current, &mut out);
            continue;
        }

        current.push(ch);
    }
    flush(&mut current, &mut out);

    out
}

fn fts_string(piece: &str) -> String {
    format!("\"{}\"", piece.replace('"', "\"\""))
}

fn like_pattern(piece: &str) -> String {
    let mut escaped = String::with_capacity(piece.len() + 2);
    escaped.push('%');
    for ch in piece.chars() {
        if matches!(ch, '\\' | '%' | '_') {
            escaped.push('\\');
        }
        escaped.push(ch);
    }
    escaped.push('%');
    escaped
}

pub fn build(term: &str, tokenizer: Tokenizer) -> Query {
    let mut fts_parts = Vec::new();
    let mut likes = Vec::new();
    let mut highlights = Vec::new();

    for piece in pieces(term) {
        highlights.push(piece.to_lowercase());

        let indexable = match tokenizer {
            Tokenizer::Words | Tokenizer::Stemmed => piece.chars().any(char::is_alphanumeric),
            Tokenizer::Ngram => piece.chars().count() >= TRIGRAM_MIN_CHARS,
        };

        if !indexable {
            likes.push(like_pattern(&piece));
            continue;
        }

        match tokenizer {
            Tokenizer::Words | Tokenizer::Stemmed => {
                fts_parts.push(format!("{}*", fts_string(&piece)))
            }
            Tokenizer::Ngram => fts_parts.push(fts_string(&piece)),
        }
    }

    Query {
        fts: (!fts_parts.is_empty()).then(|| fts_parts.join(" ")),
        likes,
        highlights,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_become_quoted_prefixes() {
        let q = build("Hello  world", Tokenizer::Words);
        assert_eq!(q.fts.as_deref(), Some("\"Hello\"* \"world\"*"));
        assert!(q.likes.is_empty());
        assert_eq!(q.highlights, vec!["hello", "world"]);
    }

    #[test]
    fn quoted_phrase_stays_together() {
        let q = build("say \"good   morning\" now", Tokenizer::Words);
        assert_eq!(
            q.fts.as_deref(),
            Some("\"say\"* \"good morning\"* \"now\"*")
        );
    }

    #[test]
    fn unclosed_quote_runs_to_the_end() {
        let q = build("\"good mor", Tokenizer::Words);
        assert_eq!(q.fts.as_deref(), Some("\"good mor\"*"));
    }

    #[test]
    fn query_syntax_is_searched_not_obeyed() {
        let q = build("NEAR(a b) body:x OR", Tokenizer::Words);
        assert_eq!(
            q.fts.as_deref(),
            Some("\"NEAR(a\"* \"b)\"* \"body:x\"* \"OR\"*")
        );
    }

    #[test]
    fn symbols_only_fall_back_to_like() {
        let q = build("🎉 100%_ok ?!", Tokenizer::Words);
        assert_eq!(q.fts.as_deref(), Some("\"100%_ok\"*"));
        assert_eq!(q.likes, vec!["%🎉%".to_string(), "%?!%".to_string()]);
    }

    #[test]
    fn like_escapes_wildcards() {
        let q = build("%_\\", Tokenizer::Words);
        assert_eq!(q.likes, vec!["%\\%\\_\\\\%".to_string()]);
    }

    #[test]
    fn ngram_short_pieces_use_like() {
        let q = build("東京 東京タワー ab", Tokenizer::Ngram);
        assert_eq!(q.fts.as_deref(), Some("\"東京タワー\""));
        assert_eq!(q.likes, vec!["%東京%".to_string(), "%ab%".to_string()]);
    }

    #[test]
    fn empty_input_is_empty() {
        assert!(build("   \"\" ", Tokenizer::Words).is_empty());
    }
}
