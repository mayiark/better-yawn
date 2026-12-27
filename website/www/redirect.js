// Sends everybody from www.getyawn.dev to the same page on getyawn.dev.
export default {
  fetch(request) {
    const url = new URL(request.url);
    url.protocol = "https:";
    url.host = "getyawn.dev";
    return Response.redirect(url.href, 301);
  },
};
