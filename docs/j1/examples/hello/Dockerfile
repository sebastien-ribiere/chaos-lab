# J1 example image: static page served by busybox httpd. Base pinned by digest.
FROM busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
ARG MESSAGE=hello-j1
RUN mkdir -p /www && echo "$MESSAGE" > /www/index.html
USER 65534
EXPOSE 8080
CMD ["httpd", "-f", "-v", "-p", "8080", "-h", "/www"]
