/*
    The half of Import-GhostToMedium.ps1 that runs in your browser.

    Import-GhostToMedium.ps1 reads the posts of Ghost, writes them to medium-stories.json and puts this text on
    the clipboard. Paste it in the console (F12 > Console) of a tab that is on medium.com and signed in. It shows
    a panel in that tab: choose the file there. It then asks Medium which stories you already have, shows which
    posts are new, and creates a draft for each of those when you press the button. Nothing is published.

    The requests are the ones the pages of Medium make themselves, from this tab, as you. Nothing is sent
    anywhere else, and no cookie is read. When Cloudflare wants to check the tab, it stops: do the check
    yourself and start again.
*/
(() => {
    'use strict';

    // The kinds of paragraph that need something of their own here. The others pass as they are in the file.
    const KIND = { text: 1, image: 4, code: 8 };
    // Under this name the tab remembers which posts it made a draft for.
    const STORE = 'ghost-to-medium';

    const core = {
        xsrf: '',
        user: '',
        pause: ms => new Promise(done => setTimeout(done, ms)),
        log: text => console.log(text),
    };

    // One request to Medium, as its own pages make it. Returns the payload of the answer, or the page.
    core.call = async function (path, { body, referrer = '/p/import', page = false, graph = false } = {}) {
        const headers = { accept: 'application/json' };
        if (page) {
            headers.accept = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8';
        } else if (!graph) {
            headers['x-obvious-cid'] = 'web';
            headers['x-client-date'] = String(Date.now());
            headers['x-xsrf-token'] = core.xsrf;
        }
        const request = { method: 'GET', credentials: 'same-origin', headers, referrer };
        if (body !== undefined) {
            request.method = 'POST';
            headers['content-type'] = 'application/json';
            request.body = JSON.stringify(body);
        }

        let response;
        for (let attempt = 1; ; attempt++) {
            response = await fetch(path, request);
            if (response.status !== 429 || attempt >= 3) {
                break;
            }
            core.log('Medium asks to slow down. Waiting a minute.');
            await core.pause(60000);
        }

        const status = response.status;
        const text = await response.text();
        if (response.headers.get('cf-mitigated') ||
            ((status === 403 || status === 503) && /Just a moment|challenge-platform|cf-chl/.test(text))) {
            throw new Error(`Cloudflare, in front of Medium, wants to check this tab (HTTP ${status} on ${path}). ` +
                'Reload the page, do the check yourself, and paste the snippet again.');
        }
        if (page) {
            if (status >= 400) {
                throw new Error(`Medium answered ${path} with HTTP ${status}.`);
            }
            return text;
        }

        let answer = null;
        try {
            answer = JSON.parse(text.replace(/^\]\)\}while\(1\);<\/x>/, ''));
        } catch {
            answer = null;
        }
        if (graph && Array.isArray(answer) && answer.length > 0) {
            answer = answer[0];
        }
        if (!answer || typeof answer !== 'object' || Array.isArray(answer)) {
            throw new Error(`Medium answered ${path} with HTTP ${status} and something that is not JSON. Are you still signed in?`);
        }
        if (graph) {
            if (status >= 400 || answer.errors) {
                const messages = (answer.errors || []).map(error => error && error.message).filter(Boolean).join(' ');
                throw new Error(`Medium refused ${path} (HTTP ${status}): ${messages}`);
            }
            return answer.data;
        }
        if (status >= 400 || !answer.success) {
            throw new Error(`Medium refused ${path} (HTTP ${status}): ${answer.error || ''}`);
        }
        return answer.payload;
    };

    // Reads from a page of Medium whether the tab is signed in, and the token its other requests need.
    core.connect = async function () {
        const page = await core.call('/p/import', { page: true, referrer: '/me/stories' });
        if (!page.includes('"isAuthenticated":true')) {
            throw new Error('This tab is not signed in to Medium. Sign in, and paste the snippet again.');
        }
        const token = /"xsrfToken":"([^"]+)"/.exec(page);
        if (!token) {
            throw new Error('The page medium.com/p/import no longer holds the token the other requests need. ' +
                'Medium has changed: this snippet has to change with it.');
        }
        core.xsrf = token[1];
        const user = /"currentUser":\{"userId":"[^"]*","username":"([^"]+)"/.exec(page);
        core.user = user ? `@${user[1]}` : 'you';
        return core.user;
    };

    // The stories of the account, as the page "Your stories" of Medium asks for them: published ones first,
    // then unlisted ones, then drafts. Only reads.
    core.listStories = async function () {
        const query = 'query StoryList($type: PostType, $paging: PagingOptions) { viewer { id latestPostsConnection(type: $type, includeResponses: false, includeSuspended: true, includeDeleted: false, paging: $paging) { pagingInfo { next { limit to } } postPreviews { postId post { id title mediumUrl canonicalUrl isPublished } } } } }';
        const stories = [];

        for (const type of ['POST_TYPE_PUBLIC', 'POST_TYPE_UNLISTED', 'POST_TYPE_DRAFT']) {
            let paging = { to: '', limit: 25, order: 'DESC' };
            // Twenty-five at a time, until Medium names no next page. The limit is there for a page that names itself.
            for (let page = 1; paging && page <= 400; page++) {
                const question = [{ operationName: 'StoryList', variables: { type, paging }, query }];
                const data = await core.call('/_/graphql', { body: question, referrer: '/me/stories', graph: true });
                const viewer = data && data.viewer;
                if (!viewer) {
                    throw new Error('Medium did not answer the question which stories you have: it does not see this tab as signed in.');
                }
                const list = viewer.latestPostsConnection;
                if (!list) {
                    break;
                }
                for (const preview of list.postPreviews || []) {
                    const post = preview && preview.post;
                    if (!post) {
                        continue;
                    }
                    const published = Boolean(post.isPublished);
                    stories.push({
                        id: String(post.id),
                        title: String(post.title || ''),
                        canonical: String(post.canonicalUrl || ''),
                        published,
                        kind: type,
                        url: published && post.mediumUrl ? String(post.mediumUrl) : `${location.origin}/p/${post.id}/edit`,
                    });
                }

                const next = list.pagingInfo && list.pagingInfo.next;
                if (next && next.to && String(next.to) !== String(paging.to)) {
                    paging = { to: String(next.to), limit: next.limit || 25, order: 'DESC' };
                    await core.pause(300);
                } else {
                    paging = null;
                }
            }
        }
        return stories;
    };

    // An address without http or https, www, the last slash and what follows a question mark, to compare by.
    core.addressKey = function (url) {
        try {
            const address = new URL(url);
            if (!/^https?:$/.test(address.protocol) || !address.hostname) {
                return '';
            }
            return (address.hostname.replace(/^www\./, '') + address.pathname.replace(/\/+$/, '')).toLowerCase();
        } catch {
            return '';
        }
    };

    // A title in its letters and digits only, so that another kind of quote or dash makes no difference.
    core.titleKey = function (title) {
        return String(title || '').replace(/[^\p{L}\p{Nd}]/gu, '').toLowerCase();
    };

    core.remembered = function () {
        try {
            return JSON.parse(localStorage.getItem(STORE) || '{}') || {};
        } catch {
            return {};
        }
    };

    core.remember = function (story, id) {
        const all = core.remembered();
        all[story.ghostId] = { mediumId: id, title: story.title, importedAt: new Date().toISOString() };
        localStorage.setItem(STORE, JSON.stringify(all));
    };

    // For each post of the file: the story Medium already has for it, or nothing. A story counts when this tab
    // made it for that post and Medium still has it, when it points back to the post, or when it has its title.
    core.compare = function (posts, onMedium) {
        const byId = new Map();
        const byAddress = new Map();
        const byTitle = new Map();
        // A published story comes before a draft in that list, and the first one for an address or a title stays.
        for (const one of onMedium) {
            byId.set(one.id, one);
            const address = core.addressKey(one.canonical);
            if (address && !byAddress.has(address)) {
                byAddress.set(address, one);
            }
            const title = core.titleKey(one.title);
            if (title && !byTitle.has(title)) {
                byTitle.set(title, one);
            }
        }
        const before = core.remembered();
        return posts.map(post => {
            const mine = before[post.ghostId];
            const existing = (mine && byId.get(mine.mediumId)) ||
                byAddress.get(core.addressKey(post.url)) ||
                byTitle.get(core.titleKey(post.title)) ||
                null;
            return { post, existing };
        });
    };

    // The paragraphs as the changes the editor of Medium sends: add a section, add a paragraph, and so on.
    core.toDeltas = function (story, uploads) {
        const used = new Set();
        const newName = () => {
            let name;
            do {
                name = Math.floor(Math.random() * 65536).toString(16).padStart(4, '0');
            } while (used.has(name));
            used.add(name);
            return name;
        };

        const deltas = [{ type: 8, index: 0, section: { name: newName(), startIndex: 0 } }];
        let section = 1;

        story.paragraphs.forEach((source, index) => {
            const name = newName();
            const markups = source.markups || [];
            let paragraph = { name, type: source.type, text: source.text, markups };
            let update = null;

            if (source.type === KIND.code) {
                // The modes of a code block in the editor of Medium: 0 is no highlighting, 1 lets Medium guess the
                // language (and guess again later), 2 is the language that is given. Without any of them the
                // paragraph is preformatted text of the old kind, not a code block.
                paragraph.codeBlockMetadata = source.lang ? { mode: 2, lang: source.lang } : { mode: 0 };
            } else if (source.type === KIND.image) {
                const file = uploads.get(source.src);
                if (file) {
                    // The editor adds an empty picture first, and then says which file it is.
                    const metadata = { id: file.fileId, originalWidth: file.imgWidth, originalHeight: file.imgHeight };
                    if (source.alt) {
                        metadata.alt = source.alt;
                    }
                    const filled = { name, type: source.type, text: source.text, markups, layout: 1, metadata };
                    update = { type: 3, index, paragraph: filled, verifySameName: true };
                    paragraph = { name, type: source.type, text: '', markups: [], layout: 1, metadata: {} };
                } else {
                    // Medium could not fetch the picture. A link to it is what is left.
                    const label = source.text || source.alt || source.src;
                    const link = { type: 3, start: 0, end: label.length, href: source.src, title: '', rel: '', anchorType: 0 };
                    paragraph = { name, type: KIND.text, text: label, markups: [link] };
                }
            }

            deltas.push({ type: 1, index, paragraph, isStartOfSection: false });
            if (source.sectionStart) {
                deltas.push({ type: 8, index: section, section: { name: newName(), startIndex: index } });
                section++;
            }
            if (update) {
                deltas.push(update);
            }
        });
        return deltas;
    };

    // Creates the draft, and sends the paragraphs. Returns the id of the story.
    core.publish = async function (story) {
        // Medium fetches each picture itself, from its address, and says under which name it keeps it.
        const uploads = new Map();
        const sources = [...new Set(story.paragraphs.filter(one => one.type === KIND.image).map(one => one.src))];
        for (const source of sources) {
            try {
                uploads.set(source, (await core.call('/_/upload-url', { body: { url: source, source: 7 } })).value);
            } catch (error) {
                if (/Cloudflare/.test(error.message)) {
                    throw error;
                }
                core.log(`Medium did not take the picture ${source}: ${error.message} The story gets a link to it instead.`);
            }
            await core.pause(300);
        }

        // The number the editor gives its session with a story. Any number will do.
        const lock = 100 + Math.floor(Math.random() * 9900);
        const draft = {
            deltas: [],
            baseRev: -1,
            coverless: true,
            importedUrl: story.url,
            importedPublishedAt: story.publishedAt,
            visibility: 0,
        };
        const post = (await core.call(`/new-story?logLockId=${lock}`, { body: draft })).value;
        const id = String(post.id);
        let revision = post.latestRev;

        try {
            // The editor saves thirty changes at a time, each time on top of the revision the last answer gave.
            const deltas = core.toDeltas(story, uploads);
            for (let offset = 0; offset < deltas.length; offset += 30) {
                const body = { id, deltas: deltas.slice(offset, offset + 30), baseRev: revision };
                const saved = (await core.call(`/p/${id}/deltas?logLockId=${lock}`, { body, referrer: `/p/${id}/edit` })).value;
                revision = saved.latestRev;
                await core.pause(500);
            }
        } catch (error) {
            throw new Error(`The draft ${location.origin}/p/${id}/edit was created but did not get all of its text. ` +
                `Delete it on Medium before you try again. ${error.message}`);
        }
        return id;
    };

    // The panel in the tab: choose the file, see what is new, press the button.
    function showPanel() {
        const make = (tag, style = {}, text = '') => {
            const element = document.createElement(tag);
            Object.assign(element.style, style);
            if (text) {
                element.textContent = text;
            }
            return element;
        };

        const old = document.getElementById(`${STORE}-panel`);
        if (old) {
            old.remove();
        }
        const panel = make('div', {
            position: 'fixed', top: '12px', right: '12px', zIndex: '2147483647', width: '560px', maxHeight: '88vh',
            overflow: 'auto', boxSizing: 'border-box', padding: '16px', background: '#ffffff', color: '#1a1a1a',
            border: '1px solid #8a8a8a', borderRadius: '8px', boxShadow: '0 6px 24px rgba(0, 0, 0, 0.25)',
            font: '13px/1.45 system-ui, -apple-system, "Segoe UI", sans-serif', textAlign: 'left',
        });
        panel.id = `${STORE}-panel`;

        const button = text => make('button', {
            padding: '6px 12px', border: '1px solid #1a1a1a', borderRadius: '4px', background: '#ffffff',
            color: '#1a1a1a', font: 'inherit', cursor: 'pointer',
        }, text);

        const head = make('div', { display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: '8px' });
        head.append(make('strong', { fontSize: '15px' }, 'Ghost to Medium'));
        const close = button('Close');
        close.addEventListener('click', () => panel.remove());
        head.append(close);

        const status = make('div', { marginBottom: '10px' }, 'Looking whether this tab is signed in to Medium…');
        const chooser = make('input', { display: 'none', marginBottom: '10px', font: 'inherit' });
        chooser.type = 'file';
        chooser.accept = '.json,application/json';
        const table = make('div', { marginBottom: '10px' });
        const actions = make('div', { display: 'none', alignItems: 'center', gap: '8px', marginBottom: '10px' });
        const most = make('input', { width: '64px', padding: '5px', font: 'inherit', border: '1px solid #8a8a8a', borderRadius: '4px' });
        most.type = 'number';
        most.min = '1';
        const start = button('');
        Object.assign(start.style, { background: '#1a1a1a', color: '#ffffff' });
        actions.append(make('label', {}, 'Create at most'), most, make('span', {}, 'drafts'), start);
        const notes = make('div', { whiteSpace: 'pre-wrap', color: '#444444' });

        panel.append(head, status, chooser, table, actions, notes);
        document.body.append(panel);

        const say = text => {
            notes.textContent += `${text}\n`;
            console.log(`[Ghost to Medium] ${text}`);
        };
        core.log = say;
        const fail = error => {
            status.textContent = error.message;
            status.style.color = '#b00020';
            console.error(error);
        };

        let rows = [];
        const draw = () => {
            table.replaceChildren();
            for (const row of rows) {
                const line = make('div', { display: 'flex', gap: '10px', padding: '3px 0', borderTop: '1px solid #e2e2e2' });
                line.append(make('span', { flex: '0 0 96px', fontWeight: '600', color: row.color || '#1a1a1a' }, row.state));
                if (row.link) {
                    const link = make('a', { color: '#1a1a1a', textDecoration: 'underline' }, row.post.title);
                    link.href = row.link;
                    link.target = '_blank';
                    link.rel = 'noopener';
                    line.append(link);
                } else {
                    line.append(make('span', {}, row.post.title));
                }
                table.append(line);
            }
        };
        const fresh = () => rows.filter(row => row.state === 'New');
        const label = () => {
            const count = Math.min(fresh().length, Math.max(1, Number(most.value) || 1));
            start.textContent = count === 1 ? 'Create 1 draft' : `Create ${count} drafts`;
        };
        most.addEventListener('input', label);

        chooser.addEventListener('change', async () => {
            const file = chooser.files && chooser.files[0];
            if (!file) {
                return;
            }
            try {
                actions.style.display = 'none';
                status.style.color = '';
                const content = JSON.parse(await file.text());
                if (!content || content.format !== 1 || !Array.isArray(content.stories)) {
                    throw new Error(`${file.name} is not a file Import-GhostToMedium.ps1 wrote.`);
                }
                status.textContent = 'Asking Medium which stories it already has. Nothing is changed there.';
                const onMedium = await core.listStories();
                const drafts = onMedium.filter(one => !one.published).length;
                rows = core.compare(content.stories, onMedium).map(({ post, existing }) => existing
                    ? { post, state: existing.published ? 'On Medium' : 'Draft exists', link: existing.url, color: '#666666' }
                    : { post, state: 'New', color: '#0a6b2d' });
                draw();
                const count = fresh().length;
                status.textContent = `Medium has ${onMedium.length} stories of yours (${onMedium.length - drafts} published or unlisted, ` +
                    `${drafts} in draft). Of the ${rows.length} posts in the file, ${count} ${count === 1 ? 'is' : 'are'} new.`;
                if (count > 0) {
                    most.max = String(count);
                    most.value = String(count);
                    label();
                    actions.style.display = 'flex';
                }
            } catch (error) {
                fail(error);
            }
        });

        start.addEventListener('click', async () => {
            const todo = fresh().slice(0, Math.max(1, Number(most.value) || 1));
            actions.style.display = 'none';
            chooser.disabled = true;
            let done = 0;
            try {
                for (const row of todo) {
                    if (done > 0) {
                        await core.pause(5000);
                    }
                    row.state = 'Working…';
                    row.color = '#8a5a00';
                    draw();
                    status.textContent = `Creating draft ${done + 1} of ${todo.length}. Keep this tab open.`;
                    try {
                        const id = await core.publish(row.post);
                        core.remember(row.post, id);
                        row.state = 'Draft made';
                        row.color = '#0a6b2d';
                        row.link = `${location.origin}/p/${id}/edit`;
                        done++;
                    } catch (error) {
                        row.state = 'Failed';
                        row.color = '#b00020';
                        throw error;
                    } finally {
                        draw();
                    }
                }
                status.textContent = `Done: ${done} ${done === 1 ? 'draft was' : 'drafts were'} created. Nothing is published. ` +
                    'They are under Stories > Drafts.';
            } catch (error) {
                fail(new Error(`Stopped after ${done} of ${todo.length}. ${error.message}`));
            }
        });

        core.connect().then(user => {
            status.textContent = `Signed in as ${user}. Choose the file medium-stories.json that the script wrote.`;
            chooser.style.display = 'block';
        }, fail);
    }

    if (typeof module === 'object' && module.exports) {
        module.exports = core;
    } else if (typeof document === 'undefined' || !/(^|\.)medium\.com$/.test(location.hostname)) {
        console.error('Paste this in the console of a tab that is on https://medium.com/p/import.');
    } else {
        showPanel();
    }
})();
