// A stand-in screen script: what visit.mjs does to a page, cut to its title.
const page = await fetch(process.argv[2]).then(response => response.text());
console.log(page.match(/<title>([^<]*)<\/title>/)?.[1] ?? '');
