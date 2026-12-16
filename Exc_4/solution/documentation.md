# Solution - Exercise 4

## 1. Start PostgreSQL Docker Container (`postgres:18`)
- Create a Docker network (so containers can resolve each other by container name) and a persistent Docker volume:
  ```sh
  docker network create orderservice-net
  docker volume create pgdata_18
  ```
- Run PostgreSQL container with environment variables, network, and persistent volume mapping:
  ```sh
  docker run -d \
    --name postgres18-db \
    --network orderservice-net \
    -p 5432:5432 \
    -e POSTGRES_USER=docker \
    -e POSTGRES_PASSWORD=docker \
    -e POSTGRES_DB=order \
    -v pgdata_18:/var/lib/postgresql/18/docker \
    postgres:18
  ```
- Connect database viewer (GoLand) via `jdbc:postgresql://localhost:5432/order`
![img.png](img.png)

---

## 2. Prepopulate Database in Code
- Implemented in `skeleton/repository/db.go` inside the `prepopulate()` function.

---

## 3. Multi-Stage Dockerfile
- Defined in `skeleton/Dockerfile`:
  - **Stage 1 (`builder`)**: Uses `golang:1.27`, sets workdir to `/app`, copies contents
  - It executes three commands:.
    1. Change all Windows Line endings (CRLF | \r\n) to Linux line endings (LF | \n)
    2. Gives execute rights to the sh file
    3. executes the file
  - **Stage 2 (`runtime`)**: Uses `alpine:latest`, copies `/app/ordersystem` from the builder stage, exposes port 3000, and sets `ENTRYPOINT ["/app/ordersystem"]`.

---

## 4. Build & Run Orderservice Container
- Build the container image:
  ```sh
  docker build -t orderservice .
  ```
- Run the orderservice container on the same network, passing the environment file:
  ```sh
  docker run -d \
  --name orderservice \
  --network orderservice-net \
  -p 3000:3000 \
  --env-file debug.env \
  orderservice
  ```

---

## 5. Scripts to Build, Run Database and Orderservice
- The commands are scripted in `skeleton/run.sh`
- To run the entire environment at once:
    ```sh
    cd skeleton
    chmod +x run.sh
    ./run.sh
    ```

---

## 6. Teardown
- Stop and remove the running containers:
  ```sh
  docker stop orderservice postgres18-db
  docker rm orderservice postgres18-db
  ```
- Remove the Docker network:
  ```sh
  docker network rm orderservice-net
  ```

---

- **Web Frontend**: `http://localhost:3000`
- **Swagger / OpenAPI Documentation**: `http://localhost:3000/openapi/index.html`