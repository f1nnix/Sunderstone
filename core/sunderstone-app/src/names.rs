//! One spelling of a name. `й` is one letter or two (`и` and a mark), and a
//! file made by another program can have either in its name; a link to it is
//! typed with the first.

use std::borrow::Cow;

/// `s` with every letter and its mark as one letter, where there is one
/// (the canonical composition of Latin, Greek and Cyrillic letters).
pub fn compose(s: &str) -> Cow<'_, str> {
    if !s.chars().any(is_mark) {
        return Cow::Borrowed(s);
    }
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match out.chars().next_back().and_then(|last| composed(last, c)) {
            Some(one) => {
                out.pop();
                out.push(one);
            }
            None => out.push(c),
        }
    }
    Cow::Owned(out)
}

pub fn is_mark(c: char) -> bool {
    ('\u{300}'..='\u{345}').contains(&c)
}

/// The letter that `letter` with `mark` is.
pub fn composed(letter: char, mark: char) -> Option<char> {
    if !is_mark(mark) {
        return None;
    }
    let (_, letters, whole) = MARKS.iter().find(|m| m.0 == mark)?;
    letters.chars().position(|l| l == letter).and_then(|i| whole.chars().nth(i))
}

/// A mark, the letters that take it, and what they become.
const MARKS: &[(char, &str, &str)] = &[
    ('\u{300}', "aAeEiIoOuUüÜnNеЕиИēĒōŌwWâÂăĂêÊôÔơƠưƯyYἀἈἁἉἐἘἑἙἠἨἡἩἰἸἱἹὀὈὁὉὐὑὙὠὨὡὩαΑεΕηΗιΙοΟυΥωΩ᾿ϊ῾ϋ¨", "àÀèÈìÌòÒùÙǜǛǹǸѐЀѝЍḕḔṑṐẁẀầẦằẰềỀồỒờỜừỪỳỲἂἊἃἋἒἚἓἛἢἪἣἫἲἺἳἻὂὊὃὋὒὓὛὢὪὣὫὰᾺὲῈὴῊὶῚὸῸὺῪὼῺ῍ῒ῝ῢ῭"),
    ('\u{301}', "aAeEiIoOuUyYcClLnNrRsSzZüÜgGåÅæÆøØ¨ϊαΑεΕηΗιΙϋοΟυΥωΩϒгГкКçÇēĒïÏkKmMõÕōŌpPũŨwWâÂăĂêÊôÔơƠưƯἀἈἁἉἐἘἑἙἠἨἡἩἰἸἱἹὀὈὁὉὐὑὙὠὨὡὩ᾿῾", "áÁéÉíÍóÓúÚýÝćĆĺĹńŃŕŔśŚźŹǘǗǵǴǻǺǽǼǿǾ΅ΐάΆέΈήΉίΊΰόΌύΎώΏϓѓЃќЌḉḈḗḖḯḮḱḰḿḾṍṌṓṒṕṔṹṸẃẂấẤắẮếẾốỐớỚứỨἄἌἅἍἔἜἕἝἤἬἥἭἴἼἵἽὄὌὅὍὔὕὝὤὬὥὭ῎῞"),
    ('\u{302}', "aAeEiIoOuUcCgGhHjJsSwWyYzZạẠẹẸọỌ", "âÂêÊîÎôÔûÛĉĈĝĜĥĤĵĴŝŜŵŴŷŶẑẐậẬệỆộỘ"),
    ('\u{303}', "aAnNoOiIuUvVâÂăĂeEêÊôÔơƠưƯyY", "ãÃñÑõÕĩĨũŨṽṼẫẪẵẴẽẼễỄỗỖỡỠữỮỹỸ"),
    ('\u{304}', "aAeEiIoOuUüÜäÄȧȦæÆǫǪöÖõÕȯȮyYиИуУgGḷḶṛṚαΑιΙυΥ", "āĀēĒīĪōŌūŪǖǕǟǞǡǠǣǢǭǬȫȪȭȬȱȰȳȲӣӢӯӮḡḠḹḸṝṜᾱᾹῑῙῡῩ"),
    ('\u{306}', "aAeEgGiIoOuUиИуУжЖаАеЕȩȨạẠαΑιΙυΥ", "ăĂĕĔğĞĭĬŏŎŭŬйЙўЎӂӁӑӐӗӖḝḜặẶᾰᾸῐῘῠῨ"),
    ('\u{307}', "cCeEgGzZaAoObBdDfFhHmMnNpPrRsSśŚšŠṣṢtTwWxXyYſS", "ċĊėĖġĠżŻȧȦȯȮḃḂḋḊḟḞḣḢṁṀṅṄṗṖṙṘṡṠṥṤṧṦṩṨṫṪẇẆẋẊẏẎẛṠ"),
    ('\u{308}', "aAeEiIoOuUyYιΙυΥϒеЕіІаАәӘжЖзЗиИоОөӨэЭуУчЧыЫhHõÕūŪwWxXt", "äÄëËïÏöÖüÜÿŸϊΪϋΫϔёЁїЇӓӒӛӚӝӜӟӞӥӤӧӦӫӪӭӬӱӰӵӴӹӸḧḦṏṎṻṺẅẄẍẌẗ"),
    ('\u{309}', "aAâÂăĂeEêÊiIoOôÔơƠuUưƯyY", "ảẢẩẨẳẲẻẺểỂỉỈỏỎổỔởỞủỦửỬỷỶ"),
    ('\u{30a}', "aAuUwy", "åÅůŮẘẙ"),
    ('\u{30b}', "oOuUуУ", "őŐűŰӳӲ"),
    ('\u{30c}', "cCdDeElLnNrRsStTzZaAiIoOuUüÜgGkKʒƷjhH", "čČďĎěĚľĽňŇřŘšŠťŤžŽǎǍǐǏǒǑǔǓǚǙǧǦǩǨǯǮǰȟȞ"),
    ('\u{30f}', "aAeEiIoOrRuUѵѴ", "ȁȀȅȄȉȈȍȌȑȐȕȔѷѶ"),
    ('\u{311}', "aAeEiIoOrRuU", "ȃȂȇȆȋȊȏȎȓȒȗȖ"),
    ('\u{313}', "αΑεΕηΗιΙοΟυωΩρ", "ἀἈἐἘἠἨἰἸὀὈὐὠὨῤ"),
    ('\u{314}', "αΑεΕηΗιΙοΟυΥωΩρΡ", "ἁἉἑἙἡἩἱἹὁὉὑὙὡὩῥῬ"),
    ('\u{31b}', "oOuU", "ơƠưƯ"),
    ('\u{323}', "bBdDhHkKlLmMnNrRsStTvVwWzZaAeEiIoOơƠuUưƯyY", "ḅḄḍḌḥḤḳḲḷḶṃṂṇṆṛṚṣṢṭṬṿṾẉẈẓẒạẠẹẸịỊọỌợỢụỤựỰỵỴ"),
    ('\u{324}', "uU", "ṳṲ"),
    ('\u{325}', "aA", "ḁḀ"),
    ('\u{326}', "sStT", "șȘțȚ"),
    ('\u{327}', "cCgGkKlLnNrRsStTeEdDhH", "çÇģĢķĶļĻņŅŗŖşŞţŢȩȨḑḐḩḨ"),
    ('\u{328}', "aAeEiIuUoO", "ąĄęĘįĮųŲǫǪ"),
    ('\u{32d}', "dDeElLnNtTuU", "ḓḒḙḘḽḼṋṊṱṰṷṶ"),
    ('\u{32e}', "hH", "ḫḪ"),
    ('\u{330}', "eEiIuU", "ḛḚḭḬṵṴ"),
    ('\u{331}', "bBdDkKlLnNrRtTzZh", "ḇḆḏḎḵḴḻḺṉṈṟṞṯṮẕẔẖ"),
    ('\u{342}', "ἀἈἁἉἠἨἡἩἰἸἱἹὐὑὙὠὨὡὩα¨η᾿ιϊ῾υϋω", "ἆἎἇἏἦἮἧἯἶἾἷἿὖὗὟὦὮὧὯᾶ῁ῆ῏ῖῗ῟ῦῧῶ"),
    ('\u{345}', "ἀἁἂἃἄἅἆἇἠἡἢἣἤἥἦἧὠὡὢὣὤὥὦὧὰαάᾶὴηήῆὼωώῶ", "ᾀᾁᾂᾃᾄᾅᾆᾇᾐᾑᾒᾓᾔᾕᾖᾗᾠᾡᾢᾣᾤᾥᾦᾧᾲᾳᾴᾷῂῃῄῇῲῳῴῷ"),
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn letters_and_marks() {
        assert!(matches!(compose("Слайды и ёлка"), Cow::Borrowed(_)));
        assert_eq!(compose("Сла\u{438}\u{306}ды"), "Слайды");
        assert_eq!(compose("\u{415}\u{308}лка \u{418}\u{306}од"), "Ёлка Йод");
        assert_eq!(compose("Cre\u{300}me bru\u{302}le\u{301}e, Bro\u{308}tchen, \u{457}жак"), "Crème brûlée, Brötchen, їжак");
        // Two marks on one letter, and a mark that makes no letter.
        assert_eq!(compose("u\u{308}\u{301}"), "ǘ");
        assert_eq!(compose("о\u{301}"), "о\u{301}");
    }

    #[test]
    fn the_table_is_whole() {
        for (mark, letters, whole) in MARKS {
            assert_eq!(letters.chars().count(), whole.chars().count(), "{mark:?}");
        }
    }
}
