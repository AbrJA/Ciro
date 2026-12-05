FROM r-base:4.2.0

ENV R_CRAN_PKGS Rcpp R6 uuid checkmate mime jsonlite digest nanonext mirai mizu mori yyjsonr promises later

RUN apt-get update && \
    apt-get install -y --no-install-recommends libssl-dev libjemalloc-dev wget && \
    install2.r $R_CRAN_PKGS

COPY . /tmp/Ciro

RUN R CMD build --no-manual --no-build-vignettes /tmp/Ciro && \
    R CMD INSTALL /Ciro*.tar.gz && \
    rm -rf /tmp/Ciro* && \
    rm /Ciro*.tar.gz

WORKDIR /

ENV LD_PRELOAD /usr/lib/x86_64-linux-gnu/libjemalloc.so

EXPOSE 8080

CMD ["Rscript", "-e", "source(system.file('examples', 'hello', 'app.R', package = 'Ciro')); backend$start(app, http_port = 8080)"]
