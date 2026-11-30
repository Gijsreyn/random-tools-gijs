<#
.SYNOPSIS
    Copies posts of a Ghost site to Medium, each as a draft, through your own browser.

.DESCRIPTION
    Medium gives out no API keys any more, and Cloudflare, in front of Medium, turns a script away even when it
    comes with the cookie of a browser. So the work is split in two:

    1. This script reads the posts from Ghost with the module Ghost (Get-GhostPost), turns the HTML Ghost renders
       into what the editor of Medium works with, and writes that to a file, medium-stories.json.
    2. Import-GhostToMedium.js, which this script puts on the clipboard, runs in the console of a browser tab
       that is on medium.com and signed in. It shows a panel in that tab. You choose the file there, it asks
       Medium which stories you already have, shows which posts are new, and creates a draft for each of those
       when you press the button.

    The requests are the ones the pages of Medium make themselves, sent from your own tab: what
    medium.com/p/import does for a draft and its pictures, and what "Your stories" does for the list. This script
    does not go to Medium, and no cookie or password is asked for.

    What a post becomes. The text is not taken from Medium's own reading of the page, because that puts every
    code block on one line and loses tables:

    - headings, paragraphs, lists, quotes, links, bold, italic and inline code;
    - code blocks, with their line breaks, and their language when Medium highlights that language;
    - pictures, with their alternative text and caption. A picture without a caption gets its alternative text
      as one, such as "Figure 1: ...". The feature image comes first;
    - a table becomes a block of aligned text, because Medium has no tables;
    - a video, an embed or a bookmark becomes a link;
    - a line (hr) becomes a new section, and the story ends with "Originally published at".

    A draft points back to the post on the Ghost site (the canonical link) and carries its date. Nothing is
    published: every story is a draft, to look at and publish yourself. Tags are not set either, Medium asks for
    those when you publish.

    Which posts are new. A post is left alone when Medium already has a story for it: one that points back to
    the post, one with the same title (compared by letters and digits), or one the same browser made for it
    before and that is still there. Published stories, unlisted stories and drafts all count, so a story you
    imported by hand is not copied again.

    This uses addresses of Medium that are not documented and can change without notice.

.EXAMPLE
    ./Import-GhostToMedium.ps1 -GhostUrl https://example.ghost.io

    Writes every public post to medium-stories.json, puts the snippet on the clipboard and says what to do in the
    browser. It asks for the Admin API key of Ghost.

.EXAMPLE
    ./Import-GhostToMedium.ps1 -GhostUrl https://example.ghost.io -Slug 'my-post'

    Writes one post.

.EXAMPLE
    ./Import-GhostToMedium.ps1 -GhostUrl https://example.ghost.io -GhostAdminApiKey (Get-Secret GHOST_LIVE_ADMIN_API_KEY) -WhatIf | Format-Table

    Shows which posts would be written, and how many paragraphs and pictures each of them becomes. Nothing is
    written, with the key from a vault.

.OUTPUTS
    An object per post: Action, Slug, Paragraphs, Images, and also Title and Story, which holds the converted
    paragraphs. Action is Ready (it is in the file), WhatIf (it would be) or Skipped (it is not published).
#>
#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    # Address of the Ghost site, such as https://example.ghost.io. Without it the module Ghost reads
    # GHOST_ADMIN_API_URL.
    [string] $GhostUrl,

    # Admin API key of the Ghost site. Without it GHOST_ADMIN_API_KEY is read, and then the script asks.
    [securestring] $GhostAdminApiKey,

    # Which posts, as a filter of Ghost. Posts for members only are left out unless you ask for them.
    [string] $Filter = 'status:published+visibility:public',

    # Only these posts, by slug. -Filter is not used then.
    [string[]] $Slug,

    # The file the stories are written to, for the browser to read. It holds the whole text of the posts.
    [string] $OutFile = (Join-Path -Path $PSScriptRoot -ChildPath 'medium-stories.json'),

    # Do not put the feature image of the post at the top of the story.
    [switch] $SkipFeatureImage,

    # Do not put the snippet for the browser on the clipboard. It is the text of Import-GhostToMedium.js.
    [switch] $SkipClipboard
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

#region HTML to a tree

$script:VoidTags = [System.Collections.Generic.HashSet[string]] [string[]] @(
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr'
)

# A tag that ends a paragraph that is still open, as a browser does.
$script:ParagraphEnders = [System.Collections.Generic.HashSet[string]] [string[]] @(
    'address', 'article', 'aside', 'blockquote', 'details', 'div', 'dl', 'fieldset', 'figcaption', 'figure',
    'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hr', 'main', 'nav', 'ol', 'p', 'pre',
    'section', 'table', 'ul'
)

$script:TokenPattern = [regex]::new(
    '<!--.*?-->|<!\[CDATA\[.*?\]\]>|<[!?][^>]*>|' +
    '<(?<close>/)?(?<tag>[a-zA-Z][a-zA-Z0-9:-]*)(?<attrs>(?:[^>"'']|"[^"]*"|''[^'']*'')*)>|' +
    '(?<text>[^<]+)|(?<text><)',
    [System.Text.RegularExpressions.RegexOptions]::Singleline
)
$script:AttributePattern = [regex]::new(
    '(?<n>[^\s"''=<>/]+)(?:\s*=\s*(?:"(?<v>[^"]*)"|''(?<v>[^'']*)''|(?<v>[^\s"''>]+)))?'
)

function New-HtmlNode {
    param([string] $Tag, [hashtable] $Attr = @{}, [string] $Text = '')

    @{ Tag = $Tag; Attr = $Attr; Text = $Text; Children = [System.Collections.Generic.List[object]]::new() }
}

function ConvertTo-HtmlTree {
    # Reads the HTML Ghost renders into a tree of nodes. It is not a browser: it knows enough for that HTML.
    param([string] $Html)

    $root = New-HtmlNode -Tag '#root'
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $stack.Push($root)
    $position = 0

    while ($position -lt $Html.Length) {
        $match = $script:TokenPattern.Match($Html, $position)
        if (-not $match.Success) {
            break
        }
        $position = $match.Index + $match.Length

        if ($match.Groups['text'].Success) {
            $text = [System.Net.WebUtility]::HtmlDecode($match.Groups['text'].Value)
            $stack.Peek().Children.Add((New-HtmlNode -Tag '#text' -Text $text))
            continue
        }
        if (-not $match.Groups['tag'].Success) {
            continue    # a comment or a doctype
        }

        $tag = $match.Groups['tag'].Value.ToLowerInvariant()
        if ($match.Groups['close'].Success) {
            if (@($stack | Where-Object { $_.Tag -eq $tag }).Count -gt 0) {
                while ($stack.Pop().Tag -ne $tag) { }
            }
            continue
        }

        $open = $stack.Peek().Tag
        if (($open -eq 'p' -and $script:ParagraphEnders.Contains($tag)) -or
            ($open -eq 'li' -and $tag -eq 'li') -or
            ($open -in 'td', 'th' -and $tag -in 'td', 'th')) {
            [void] $stack.Pop()
        }

        $attributes = @{}
        $source = $match.Groups['attrs'].Value
        foreach ($attribute in $script:AttributePattern.Matches($source)) {
            $name = $attribute.Groups['n'].Value.ToLowerInvariant()
            $attributes[$name] = [System.Net.WebUtility]::HtmlDecode($attribute.Groups['v'].Value)
        }
        $node = New-HtmlNode -Tag $tag -Attr $attributes
        $stack.Peek().Children.Add($node)

        if ($tag -in 'script', 'style') {
            # What is in there is not text of the post.
            $end = $Html.IndexOf("</$tag", $position, [System.StringComparison]::OrdinalIgnoreCase)
            $close = if ($end -ge 0) { $Html.IndexOf('>', $end) } else { -1 }
            $position = if ($close -ge 0) { $close + 1 } else { $Html.Length }
            continue
        }
        if (-not $script:VoidTags.Contains($tag) -and -not $source.TrimEnd().EndsWith('/')) {
            $stack.Push($node)
        }
    }

    $root
}

function Get-NodeText {
    # All text below a node, as it is written: for a code block and the cell of a table.
    param($Node)

    if ($Node.Tag -eq '#text') {
        return $Node.Text
    }
    if ($Node.Tag -eq 'br') {
        return "`n"
    }
    $text = [System.Text.StringBuilder]::new()
    foreach ($child in $Node.Children) {
        [void] $text.Append((Get-NodeText -Node $child))
    }
    $text.ToString()
}

function Find-HtmlNode {
    # The nodes below a node with one of these tags, or with a class that matches, in the order of the text.
    param($Node, [string[]] $Tag = @(), [string] $Class, [string[]] $NotBelow = @())

    foreach ($child in $Node.Children) {
        if ($child.Tag -in $NotBelow) {
            continue
        }
        if ($child.Tag -in $Tag -or ($Class -and [string] $child.Attr['class'] -match $Class)) {
            $child
        }
        if ($child.Children.Count -gt 0) {
            Find-HtmlNode -Node $child -Tag $Tag -Class $Class -NotBelow $NotBelow
        }
    }
}

#endregion

#region A tree to the paragraphs of Medium

# The kinds of paragraph in the editor of Medium.
$script:Kind = @{ Text = 1; Heading = 3; Image = 4; Quote = 6; Code = 8; Bullet = 9; Number = 10; SubHeading = 13 }

# The kinds of markup inside a paragraph: bold, italic, link and code.
$script:InlineMarkup = @{
    strong = 1; b = 1
    em = 2; i = 2; cite = 2
    a = 3
    code = 10; kbd = 10; samp = 10; tt = 10
}

# A tag that starts something of its own, and so ends the text that was being collected.
$script:BlockTags = [System.Collections.Generic.HashSet[string]] [string[]] @(
    'address', 'article', 'aside', 'audio', 'blockquote', 'dd', 'details', 'div', 'dl', 'dt', 'embed', 'fieldset',
    'figcaption', 'figure', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hr', 'iframe', 'li',
    'main', 'nav', 'object', 'ol', 'p', 'pre', 'section', 'summary', 'table', 'ul', 'video'
)

# The languages Medium highlights, by the names a post can give them. A block in any other language, such as
# PowerShell, is sent without one: Medium then shows it as it is, which is better than its guess.
$script:Languages = @{}
foreach ($name in @(
        'bash', 'c', 'cpp', 'csharp', 'css', 'dart', 'diff', 'go', 'graphql', 'ini', 'java', 'javascript', 'json',
        'kotlin', 'less', 'lua', 'makefile', 'markdown', 'objectivec', 'perl', 'php', 'python', 'r', 'ruby', 'rust',
        'scss', 'shell', 'sql', 'swift', 'terraform', 'typescript', 'vbnet', 'wasm', 'xml', 'yaml'
    )) {
    $script:Languages[$name] = $name
}
foreach ($alias in @{
        sh = 'bash'; zsh = 'bash'; console = 'shell'; 'c++' = 'cpp'; cs = 'csharp'; 'c#' = 'csharp'
        golang = 'go'; toml = 'ini'; js = 'javascript'; jsx = 'javascript'; kt = 'kotlin'; md = 'markdown'
        py = 'python'; rb = 'ruby'; rs = 'rust'; tf = 'terraform'; hcl = 'terraform'; ts = 'typescript'
        tsx = 'typescript'; vb = 'vbnet'; html = 'xml'; svg = 'xml'; yml = 'yaml'; patch = 'diff'; jsonc = 'json'
    }.GetEnumerator()) {
    $script:Languages[$alias.Key] = $alias.Value
}

function Resolve-Link {
    # An address as a reader of Medium needs it: with the address of the site in front of /a-page/ and #a-heading.
    param([string] $Address)

    $Address = "$Address".Trim()
    if (-not $Address) {
        return ''
    }
    try {
        [uri]::new([uri] $script:Doc.BaseUrl, $Address).AbsoluteUri
    }
    catch {
        $Address
    }
}

function Add-Paragraph {
    param(
        [int] $Type,
        [string] $Text = '',
        [object[]] $Markups = @(),
        [string] $Lang = '',
        [string] $Src = '',
        [string] $Alt = ''
    )

    $paragraphs = $script:Doc.Paragraphs
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($markup in $Markups) {
        $list.Add($markup)
    }
    $paragraphs.Add(@{
            Type         = $Type
            Text         = $Text
            Markups      = $list
            Lang         = $Lang
            Src          = $Src
            Alt          = $Alt
            SectionStart = $script:Doc.PendingSection -and $paragraphs.Count -gt 0
        })
    $script:Doc.PendingSection = $false
}

function New-Run {
    # The text of one paragraph while it is collected, and the markup in it.
    @{
        Text       = [System.Text.StringBuilder]::new()
        Markups    = [System.Collections.Generic.List[object]]::new()
        Generation = 0
    }
}

function Get-RunContent {
    # The text of a run without the space around it, and its markup moved along.
    param($Run)

    $text = $Run.Text.ToString()
    $lead = $text.Length - $text.TrimStart().Length
    $trimmed = $text.Trim()
    $markups = foreach ($markup in $Run.Markups) {
        $start = [Math]::Max(0, $markup.start - $lead)
        $end = [Math]::Min($trimmed.Length, $markup.end - $lead)
        if ($end -gt $start) {
            $markup.start = $start
            $markup.end = $end
            $markup
        }
    }
    @{ Text = $trimmed; Markups = @($markups) }
}

function Complete-Run {
    # Makes a paragraph of what was collected, and starts over.
    param($Run, [int] $Type)

    $content = Get-RunContent -Run $Run
    [void] $Run.Text.Clear()
    $Run.Markups.Clear()
    $Run.Generation++
    if ($content.Text.Length -gt 0) {
        Add-Paragraph -Type $Type -Text $content.Text -Markups $content.Markups
    }
}

function Add-Inline {
    # Adds a node that is part of a line of text to the run: its text, and what it is as markup.
    param($Node, $Run, [int] $Type)

    $text = $Run.Text
    switch ($Node.Tag) {
        '#text' {
            $value = $Node.Text -replace '\s+', ' '
            if ($text.Length -eq 0 -or $text[$text.Length - 1] -in ' ', "`n") {
                $value = $value.TrimStart(' ')
            }
            [void] $text.Append($value)
            return
        }
        'br' {
            while ($text.Length -gt 0 -and $text[$text.Length - 1] -eq ' ') {
                $text.Length--
            }
            [void] $text.Append("`n")
            return
        }
        'img' {
            # A picture is a paragraph of its own on Medium.
            Complete-Run -Run $Run -Type $Type
            Add-Image -Node $Node
            return
        }
        { $_ -in 'script', 'style', 'svg', 'template', 'noscript', 'button' } {
            return
        }
    }

    $generation = $Run.Generation
    $start = $text.Length
    foreach ($child in $Node.Children) {
        if ($script:BlockTags.Contains($child.Tag)) {
            Complete-Run -Run $Run -Type $Type
            Convert-Block -Node $child -Type $Type
        }
        else {
            Add-Inline -Node $child -Run $Run -Type $Type
        }
    }

    $markupType = $script:InlineMarkup[$Node.Tag]
    if (-not $markupType) {
        return
    }
    if ($Run.Generation -ne $generation) {
        $start = 0
    }
    if ($text.Length -le $start) {
        return
    }
    $markup = [ordered]@{ type = $markupType; start = $start; end = $text.Length }
    if ($Node.Tag -eq 'a') {
        $href = Resolve-Link -Address $Node.Attr['href']
        if (-not $href) {
            return
        }
        $markup.href = $href
        $markup.title = ''
        $markup.rel = ''
        $markup.anchorType = 0
    }
    $Run.Markups.Add($markup)
}

function Convert-ChildNode {
    # The children of a node, as paragraphs of this kind where they are text.
    param($Node, [int] $Type)

    $run = New-Run
    foreach ($child in $Node.Children) {
        if ($script:BlockTags.Contains($child.Tag)) {
            Complete-Run -Run $run -Type $Type
            Convert-Block -Node $child -Type $Type
        }
        else {
            Add-Inline -Node $child -Run $run -Type $Type
        }
    }
    Complete-Run -Run $run -Type $Type
}

function Add-Image {
    param($Node, $Caption)

    $src = [string] $Node.Attr['src']
    if (-not $src -or $src.StartsWith('data:')) {
        return
    }
    $content = @{ Text = ''; Markups = @() }
    if ($Caption) {
        $run = New-Run
        foreach ($child in $Caption.Children) {
            Add-Inline -Node $child -Run $run -Type $script:Kind.Text
        }
        $content = Get-RunContent -Run $run
    }
    # A picture without a caption gets its alternative text as one ("Figure 1: ..."), unless that is only the
    # name of the file.
    $alt = Get-AltCaption -Alt ([string] $Node.Attr['alt'])
    if (-not $content.Text -and $alt.Text -and $alt.Text -notmatch '\.(avif|gif|jpe?g|png|svg|webp)$') {
        $content = $alt
    }
    $image = @{
        Type    = $script:Kind.Image
        Text    = $content.Text
        Markups = $content.Markups
        Src     = Resolve-Link -Address $src
        Alt     = $alt.Text
    }
    Add-Paragraph @image
}

function Get-AltSource {
    # Ghost leaves `code` out of the alternative text of a picture that was written in Markdown: "Run `test` now"
    # becomes "Run  now". This reads the Markdown of the post, and returns what was written by what is left of it.
    param([string] $Lexical)

    $written = @{}
    if (-not $Lexical) {
        return $written
    }
    try {
        $cards = @(($Lexical | ConvertFrom-Json -Depth 100).root.children | Where-Object { $_.type -eq 'markdown' })
        foreach ($card in $cards) {
            foreach ($match in [regex]::Matches([string] $card.markdown, '!\[([^\]\r\n]*`[^\]\r\n]*)\]')) {
                $whole = ($match.Groups[1].Value -replace '\s+', ' ').Trim()
                $left = (($whole -replace '`[^`]+`', '') -replace '\s+', ' ').Trim()
                # Two pictures that leave the same text cannot be told apart: neither is filled in then.
                $written[$left] = if ($written.ContainsKey($left) -and $written[$left] -cne $whole) { '' } else { $whole }
            }
        }
    }
    catch {
        Write-Verbose -Message "The Markdown of the post could not be read for its alternative texts: $_"
    }
    $written
}

function Get-AltCaption {
    # An alternative text as the text of a caption, with what is between `backticks` as code.
    param([string] $Alt)

    $source = ($Alt -replace '\s+', ' ').Trim()
    $whole = if ($source) { [string] $script:Doc.AltSource[$source] } else { '' }
    if ($whole) {
        $source = $whole
    }

    $text = [System.Text.StringBuilder]::new()
    $markups = [System.Collections.Generic.List[object]]::new()
    $at = 0
    foreach ($match in [regex]::Matches($source, '`([^`]+)`')) {
        [void] $text.Append($source.Substring($at, $match.Index - $at))
        $start = $text.Length
        [void] $text.Append($match.Groups[1].Value)
        $markups.Add([ordered]@{ type = 10; start = $start; end = $text.Length })
        $at = $match.Index + $match.Length
    }
    [void] $text.Append($source.Substring($at))
    @{ Text = $text.ToString(); Markups = @($markups) }
}

function Add-Code {
    param($Node)

    $text = (Get-NodeText -Node $Node) -replace "`r`n?", "`n"
    $text = $text.Trim("`n").TrimEnd()
    if (-not $text) {
        return
    }
    $classes = @($Node.Attr['class']) + @(Find-HtmlNode -Node $Node -Tag 'code' | ForEach-Object { $_.Attr['class'] })
    $lang = ''
    if ("$classes" -match '(?:^|\s)lang(?:uage)?-([^\s]+)') {
        $lang = [string] $script:Languages[$Matches[1].ToLowerInvariant()]
    }
    Add-Paragraph -Type $script:Kind.Code -Text $text -Lang $lang
}

function Add-LinkParagraph {
    # A paragraph that is one link: for what Medium cannot be given, such as a video.
    param([string] $Address, [string] $Label)

    $href = Resolve-Link -Address $Address
    if (-not $href) {
        return
    }
    if ($href -match '^https?://(?:www\.)?youtube(?:-nocookie)?\.com/embed/([\w-]+)') {
        $href = "https://www.youtube.com/watch?v=$($Matches[1])"
    }
    $text = if ($Label) { $Label } else { $href }
    $link = [ordered]@{ type = 3; start = 0; end = $text.Length; href = $href; title = ''; rel = ''; anchorType = 0 }
    Add-Paragraph -Type $script:Kind.Text -Text $text -Markups $link
}

function Add-Table {
    # Medium has no tables. A table becomes a block of text with its columns aligned.
    param($Node)

    $rows = foreach ($row in Find-HtmlNode -Node $Node -Tag 'tr') {
        $cells = foreach ($cell in $row.Children | Where-Object { $_.Tag -in 'td', 'th' }) {
            ((Get-NodeText -Node $cell) -replace '\s+', ' ').Trim()
        }
        , @{ Cells = @($cells); IsHeader = @($row.Children | Where-Object { $_.Tag -eq 'th' }).Count -gt 0 }
    }
    $rows = @($rows | Where-Object { $_.Cells.Count -gt 0 })
    if ($rows.Count -eq 0) {
        return
    }
    $columns = ($rows | ForEach-Object { $_.Cells.Count } | Measure-Object -Maximum).Maximum
    $widths = foreach ($column in 0..($columns - 1)) {
        ($rows | ForEach-Object { if ($column -lt $_.Cells.Count) { $_.Cells[$column].Length } else { 0 } } |
            Measure-Object -Maximum).Maximum
    }
    $widths = @($widths)
    $lines = foreach ($row in $rows) {
        $cells = foreach ($column in 0..($columns - 1)) {
            $value = if ($column -lt $row.Cells.Count) { $row.Cells[$column] } else { '' }
            $value.PadRight($widths[$column])
        }
        ($cells -join ' | ').TrimEnd()
        if ($row.IsHeader) {
            (@($widths | ForEach-Object { '-' * [Math]::Max(1, $_) }) -join ' | ')
        }
    }
    Add-Paragraph -Type $script:Kind.Code -Text ($lines -join "`n")
}

function Add-CalloutLabel {
    # > [!NOTE] is how a note is written in Markdown. On Medium it reads better as "Note: ...".
    param($Paragraph)

    $match = [regex]::Match($Paragraph.Text, '^\[!([A-Za-z]+)\]\s*')
    if (-not $match.Success) {
        return
    }
    $word = $match.Groups[1].Value
    $label = $word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1).ToLowerInvariant() + ':'
    $shift = $label.Length + 1 - $match.Length
    $Paragraph.Text = "$label $($Paragraph.Text.Substring($match.Length))"
    $markups = [System.Collections.Generic.List[object]]::new()
    $markups.Add([ordered]@{ type = 1; start = 0; end = $label.Length })
    foreach ($markup in $Paragraph.Markups) {
        $markup.start = [Math]::Max($label.Length + 1, $markup.start + $shift)
        $markup.end = $markup.end + $shift
        if ($markup.end -gt $markup.start) {
            $markups.Add($markup)
        }
    }
    $Paragraph.Markups = $markups
}

function Convert-Figure {
    # A card of the editor of Ghost: a picture, a gallery, a code block, a bookmark, or something that plays.
    param($Node, [int] $Type)

    $class = [string] $Node.Attr['class']
    $caption = @(Find-HtmlNode -Node $Node -Tag 'figcaption') | Select-Object -First 1

    if ($class -match 'kg-bookmark-card') {
        $link = @(Find-HtmlNode -Node $Node -Tag 'a') | Select-Object -First 1
        $title = @(Find-HtmlNode -Node $Node -Class 'kg-bookmark-title') | Select-Object -First 1
        if ($link) {
            $label = if ($title) { ((Get-NodeText -Node $title) -replace '\s+', ' ').Trim() } else { '' }
            Add-LinkParagraph -Address $link.Attr['href'] -Label $label
            return
        }
    }

    $player = @(Find-HtmlNode -Node $Node -Tag 'iframe', 'video', 'audio' -NotBelow 'figcaption') |
        Select-Object -First 1
    if ($player) {
        $label = if ($caption) { ((Get-NodeText -Node $caption) -replace '\s+', ' ').Trim() } else { '' }
        Add-LinkParagraph -Address $player.Attr['src'] -Label $label
        return
    }

    $images = @(Find-HtmlNode -Node $Node -Tag 'img' -NotBelow 'figcaption')
    if ($images.Count -gt 0) {
        foreach ($image in $images) {
            # The caption of a gallery goes below its last picture.
            $last = [object]::ReferenceEquals($image, $images[-1])
            Add-Image -Node $image -Caption $(if ($last) { $caption })
        }
        return
    }

    $code = @(Find-HtmlNode -Node $Node -Tag 'pre') | Select-Object -First 1
    if ($code) {
        Add-Code -Node $code
        if ($caption) {
            Convert-ChildNode -Node $caption -Type $script:Kind.Text
        }
        return
    }

    Convert-ChildNode -Node $Node -Type $Type
}

function Convert-Block {
    param($Node, [int] $Type)

    $class = [string] $Node.Attr['class']
    switch -Regex ($Node.Tag) {
        '^h[12]$' { Convert-ChildNode -Node $Node -Type $script:Kind.Heading; return }
        '^h[3-6]$' { Convert-ChildNode -Node $Node -Type $script:Kind.SubHeading; return }
        '^(ul|ol)$' {
            $item = if ($Node.Tag -eq 'ol') { $script:Kind.Number } else { $script:Kind.Bullet }
            Convert-ChildNode -Node $Node -Type $item
            return
        }
        '^blockquote$' {
            $first = $script:Doc.Paragraphs.Count
            Convert-ChildNode -Node $Node -Type $script:Kind.Quote
            if ($script:Doc.Paragraphs.Count -gt $first -and $script:Doc.Paragraphs[$first].Type -eq $script:Kind.Quote) {
                Add-CalloutLabel -Paragraph $script:Doc.Paragraphs[$first]
            }
            return
        }
        '^pre$' { Add-Code -Node $Node; return }
        '^figure$' { Convert-Figure -Node $Node -Type $Type; return }
        '^table$' { Add-Table -Node $Node; return }
        '^hr$' { $script:Doc.PendingSection = $true; return }
        '^(iframe|video|audio|embed|object)$' {
            $address = if ($Node.Attr['src']) { $Node.Attr['src'] } else { $Node.Attr['data'] }
            Add-LinkParagraph -Address $address
            return
        }
    }

    if ($class -match 'kg-callout-card') {
        $text = @(Find-HtmlNode -Node $Node -Class 'kg-callout-text') | Select-Object -First 1
        if ($text) {
            Convert-ChildNode -Node $text -Type $script:Kind.Quote
            return
        }
    }
    if ($class -match 'kg-(audio|video|file)-card') {
        $player = @(Find-HtmlNode -Node $Node -Tag 'audio', 'video', 'a') | Select-Object -First 1
        $title = @(Find-HtmlNode -Node $Node -Class 'kg-(audio|file-card)-title') | Select-Object -First 1
        if ($player) {
            $address = if ($player.Attr['src']) { $player.Attr['src'] } else { $player.Attr['href'] }
            $label = if ($title) { ((Get-NodeText -Node $title) -replace '\s+', ' ').Trim() } else { '' }
            Add-LinkParagraph -Address $address -Label $label
            return
        }
    }

    # A paragraph, the item of a list, or a box around other things. A paragraph inside a quote or inside the
    # item of a list is of that kind.
    Convert-ChildNode -Node $Node -Type $Type
}

function ConvertTo-MediumStory {
    # A post of Ghost as the paragraphs of a story on Medium: its title, its excerpt, its feature image, its text.
    param($Post)

    $published = ([datetime] $Post.published_at).ToUniversalTime()
    $script:Doc = @{
        Paragraphs     = [System.Collections.Generic.List[object]]::new()
        PendingSection = $false
        BaseUrl        = [string] $Post.url
        AltSource      = Get-AltSource -Lexical ([string] $Post.PSObject.Properties['lexical']?.Value)
    }

    Add-Paragraph -Type $script:Kind.Heading -Text (([string] $Post.title) -replace '\s+', ' ').Trim()
    if ($Post.custom_excerpt) {
        Add-Paragraph -Type $script:Kind.SubHeading -Text (([string] $Post.custom_excerpt) -replace '\s+', ' ').Trim()
    }
    if ($Post.feature_image -and -not $SkipFeatureImage) {
        $image = New-HtmlNode -Tag 'img' -Attr @{ src = $Post.feature_image; alt = [string] $Post.feature_image_alt }
        $caption = if ($Post.feature_image_caption) { ConvertTo-HtmlTree -Html $Post.feature_image_caption }
        Add-Image -Node $image -Caption $caption
    }

    Convert-ChildNode -Node (ConvertTo-HtmlTree -Html ([string] $Post.html)) -Type $script:Kind.Text

    # The last lines, as the import of Medium writes them, in a section of their own.
    $site = ([uri] $Post.url).GetLeftPart([System.UriPartial]::Authority)
    $day = $published.ToString('MMMM d, yyyy', [cultureinfo]::InvariantCulture)
    $text = "Originally published at $site on $day."
    $start = 'Originally published at '.Length
    $markups = @(
        [ordered]@{ type = 3; start = $start; end = $start + $site.Length; href = [string] $Post.url; title = ''; rel = ''; anchorType = 0 }
        [ordered]@{ type = 2; start = 0; end = $text.Length }
    )
    $script:Doc.PendingSection = $true
    Add-Paragraph -Type $script:Kind.Text -Text $text -Markups $markups

    @{
        Url         = [string] $Post.url
        PublishedAt = [System.DateTimeOffset]::new($published).ToUnixTimeMilliseconds()
        Paragraphs  = $script:Doc.Paragraphs
    }
}

#endregion

#region The posts of Ghost, to a file for the browser

$snippet = Join-Path -Path $PSScriptRoot -ChildPath 'Import-GhostToMedium.js'
if (-not (Test-Path -LiteralPath $snippet)) {
    throw "Import-GhostToMedium.js has to be next to this script: it is the part that runs in the browser."
}
if (-not (Get-Module -Name 'Ghost' -ListAvailable)) {
    throw 'This script reads the posts with the module Ghost. Install it first: Install-Module -Name Ghost'
}
Import-Module -Name 'Ghost'

$connect = @{}
if ($GhostUrl) {
    $connect['Url'] = $GhostUrl
}
if (-not $GhostAdminApiKey -and -not $env:GHOST_ADMIN_API_KEY) {
    $GhostAdminApiKey = Read-Host -Prompt 'Paste the Admin API key of the Ghost site' -AsSecureString
}
if ($GhostAdminApiKey) {
    $connect['AdminApiKey'] = $GhostAdminApiKey
}

$connection = Connect-Ghost @connect
try {
    Write-Information -MessageData "Reading the posts of $($connection.Url). Nothing is changed there."
    # lexical is how the post was written, which is where the Markdown of its pictures is.
    $read = @{ Formats = 'html', 'lexical'; Include = 'tags' }
    $posts = if ($Slug) {
        foreach ($one in $Slug) {
            Get-GhostPost -Slug $one @read
        }
    }
    else {
        Get-GhostPost -Filter $Filter -Order 'published_at asc' @read
    }
    $posts = @($posts)
}
finally {
    Disconnect-Ghost
}
Write-Information -MessageData "$($posts.Count) posts were read."

$target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
$write = $PSCmdlet.ShouldProcess($target, 'Write the stories for the browser')
$display = [System.Management.Automation.PSPropertySet]::new(
    'DefaultDisplayPropertySet', [string[]] ('Action', 'Slug', 'Paragraphs', 'Images'))
$stories = [System.Collections.Generic.List[object]]::new()
$local = $false

foreach ($post in $posts) {
    $result = [ordered]@{
        Action     = 'Skipped'
        Slug       = [string] $post.slug
        Title      = [string] $post.title
        Paragraphs = 0
        Images     = 0
        Story      = $null
    }
    $emit = {
        $object = [pscustomobject] $result
        $object | Add-Member -MemberType MemberSet -Name 'PSStandardMembers' -Value ([System.Management.Automation.PSMemberInfo[]] @($display))
        $object
    }

    if ($post.status -ne 'published') {
        Write-Warning -Message "$($post.slug) is not published on the site, so Medium has no page to point back to. It was skipped."
        & $emit
        continue
    }
    if ($post.visibility -ne 'public') {
        Write-Warning -Message "$($post.slug) is for $($post.visibility) only on the site. Its draft on Medium holds all of its text."
    }
    if (([uri] $post.url).IsLoopback) {
        $local = $true
    }

    $story = ConvertTo-MediumStory -Post $post
    $result.Paragraphs = $story.Paragraphs.Count
    $result.Images = @($story.Paragraphs | Where-Object { $_.Type -eq $script:Kind.Image }).Count
    $result.Story = $story
    $result.Action = if ($write) { 'Ready' } else { 'WhatIf' }

    # The names the snippet reads. It numbers the paragraphs and asks Medium for the pictures itself.
    $stories.Add([ordered]@{
            ghostId     = [string] $post.id
            slug        = [string] $post.slug
            title       = [string] $post.title
            url         = $story.Url
            publishedAt = $story.PublishedAt
            paragraphs  = @($story.Paragraphs | ForEach-Object {
                    [ordered]@{
                        type         = $_.Type
                        text         = $_.Text
                        markups      = @($_.Markups)
                        lang         = $_.Lang
                        src          = $_.Src
                        alt          = $_.Alt
                        sectionStart = [bool] $_.SectionStart
                    }
                })
        })

    & $emit
}

if ($local) {
    Write-Warning -Message "$($connection.Url) is a site on this machine. Medium cannot fetch its pictures, and the stories would point back to it."
}
if ($stories.Count -eq 0) {
    Write-Information -MessageData 'There is no post to write.'
    return
}
if (-not $write) {
    return
}

$file = [ordered]@{
    format  = 1
    site    = [string] $connection.Url
    created = [datetime]::UtcNow.ToString('o')
    stories = @($stories)
}
ConvertTo-Json -InputObject $file -Depth 8 -Compress | Set-Content -LiteralPath $target -Encoding utf8

$copied = $false
if (-not $SkipClipboard) {
    try {
        Set-Clipboard -Value (Get-Content -LiteralPath $snippet -Raw)
        $copied = $true
    }
    catch {
        Write-Warning -Message "The clipboard could not be filled: $_"
    }
}

$paste = if ($copied) { 'paste (the snippet is on the clipboard)' } else { "paste the text of $snippet" }
Write-Information -MessageData @"
$($stories.Count) stories were written to $target.

What is left is done in the browser where you are signed in to Medium:
  1. Open https://medium.com/p/import
  2. Press F12, choose Console, $paste and press Enter.
     Chrome and Edge ask you to type "allow pasting" first, the first time.
  3. In the panel that appears on the page, choose the file $target
  4. Look at which posts are new, and press the button to create the drafts.
"@

#endregion
